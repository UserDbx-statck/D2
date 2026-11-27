import Foundation

struct CodexAdvice: Codable {
    let verdict: String            // "SAFE", "CAUTION", "RETREAT_NOW"
    let gankProbability: Int       // 0..100
    let farmRiskSummary: String
    let primaryThreats: [String]
    let calloutZH: String

    enum CodingKeys: String, CodingKey {
        case verdict
        case gankProbability = "gank_probability"
        case farmRiskSummary = "farm_risk_summary"
        case primaryThreats = "primary_threats"
        case calloutZH = "callout_zh"
    }
}

enum CodexAdvisorError: Error, LocalizedError {
    case executableNotFound
    case processFailed(Int32, String)
    case timedOut
    case invalidOutput(String)

    var errorDescription: String? {
        switch self {
        case .executableNotFound:
            return "Local `codex` CLI was not found. Set `codexExecutable` in config or add codex to PATH."
        case .processFailed(let code, let stderr):
            return "codex exec failed (exit \(code)): \(stderr)"
        case .timedOut:
            return "codex exec timed out."
        case .invalidOutput(let raw):
            return "codex exec returned non-conforming JSON: \(raw)"
        }
    }
}

/// Invokes the user's locally subscribed `codex` CLI (`codex exec`) in ephemeral read-only mode
/// with strict JSON schema output.
final class CodexAdvisor: @unchecked Sendable {
    private let executablePath: String
    private let model: String?
    private let timeoutSeconds: Double
    private let schemaFileURL: URL

    private static let responseSchemaJSON = """
    {
      "type": "object",
      "additionalProperties": false,
      "required": ["verdict", "gank_probability", "farm_risk_summary", "primary_threats", "callout_zh"],
      "properties": {
        "verdict": {
          "type": "string",
          "enum": ["SAFE", "CAUTION", "RETREAT_NOW"]
        },
        "gank_probability": {
          "type": "integer",
          "minimum": 0,
          "maximum": 100
        },
        "farm_risk_summary": {
          "type": "string"
        },
        "primary_threats": {
          "type": "array",
          "items": { "type": "string" }
        },
        "callout_zh": {
          "type": "string"
        }
      }
    }
    """

    init(executablePath: String, model: String? = nil, timeoutSeconds: Double = 18.0) throws {
        self.executablePath = executablePath
        self.model = model
        self.timeoutSeconds = max(3.0, timeoutSeconds)

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("DotaGankSense", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let schemaURL = tmpDir.appendingPathComponent("codex_response_schema.json")
        try Self.responseSchemaJSON.write(to: schemaURL, atomically: true, encoding: .utf8)
        self.schemaFileURL = schemaURL
    }

    func analyze(
        match: MatchState,
        report: RiskReport,
        minimapImagePath: String? = nil
    ) async throws -> CodexAdvice {
        let prompt = buildPrompt(match: match, report: report)
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DotaGankSense/codex_out_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: outURL) }

        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let advice = try self.runCodexSync(prompt: prompt, outURL: outURL, imagePath: minimapImagePath)
                    cont.resume(returning: advice)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func buildPrompt(match: MatchState, report: RiskReport) -> String {
        let enemyLines = report.enemies.map { e -> String in
            let vis = e.visibleNow ? "VISIBLE" : (e.everSeen ? "MISSING \(Int(e.missingSeconds))s" : "NEVER_SEEN")
            let travel = e.estimatedTravelSec >= 0 ? String(format: "%.1fs", e.estimatedTravelSec) : "unknown"
            return "- \(e.heroName): status=\(vis), last_seen_zone=\(e.lastSeenZone) (\(String(format: "%.2f,%.2f", e.lastSeenX, e.lastSeenY))), est_travel_to_me=\(travel), threat_weight=\(String(format: "%.2f", e.threatWeight)), sub_risk=\(Int(e.individualRisk))"
        }.joined(separator: "\n")

        return """
        You are a real-time Dota 2 tactical gank-risk analyst. Do NOT run any shell commands or inspect files. Analyze ONLY the telemetry below and respond strictly matching the JSON schema.

        Match Telemetry:
        - clock_time: \(Int(match.clockTime))s, daytime: \(match.daytime), nightstalker_night: \(match.nightstalkerNight)
        - my_hero: \(match.localHeroName) (Lv \(match.localLevel)), team: \(match.teamIsRadiant ? "Radiant" : "Dire")
        - my_pos: \(report.localZone) (\(String(format: "%.2f,%.2f", report.localPosX, report.localPosY))), lane_exposure: \(String(format: "%.2f", report.laneExposure))
        - my_survivability: HP=\(Int(match.localHPPercent * 100))%, MP=\(Int(match.localManaPercent * 100))%, TP=\(match.hasTPReady), BKB=\(match.hasBKBReady), Escape=\(match.hasEscapeReady)
        - deterministic_scores: gank_risk=\(Int(report.gankRiskScore))/100, farm_risk=\(Int(report.farmRiskScore))/100, missing_enemies=\(report.missingEnemyCount)/\(report.trackedEnemyCount)

        Enemy Last-Seen Tracker:
        \(enemyLines)

        Requirements:
        - `callout_zh`: one crisp spoken Chinese tactical alert (<= 35 Chinese chars) stating who is missing, where they were last seen, and whether to retreat or keep farming.
        - `farm_risk_summary`: concise Chinese assessment of lane-farming risk.
        """
    }

    private func runCodexSync(prompt: String, outURL: URL, imagePath: String?) throws -> CodexAdvice {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)

        // Ensure node binary directory is in PATH (critical when codex is installed under nvm)
        var env = ProcessInfo.processInfo.environment
        let binDir = URL(fileURLWithPath: executablePath).deletingLastPathComponent().path
        let existingPath = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = "\(binDir):\(existingPath)"
        proc.environment = env

        var args = [
            "exec",
            "--skip-git-repo-check",
            "--ephemeral",
            "-s", "read-only",
            "--color", "never",
            "--output-schema", schemaFileURL.path,
            "-o", outURL.path
        ]
        if let model = model, !model.isEmpty {
            args.append(contentsOf: ["-m", model])
        }
        if let imagePath = imagePath, FileManager.default.fileExists(atPath: imagePath) {
            args.append(contentsOf: ["-i", imagePath])
        }
        args.append("-") // read prompt from stdin
        proc.arguments = args

        let stdinPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe

        try proc.run()

        if let promptData = prompt.data(using: .utf8) {
            stdinPipe.fileHandleForWriting.write(promptData)
        }
        try? stdinPipe.fileHandleForWriting.close()

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }

        if proc.isRunning {
            proc.terminate()
            throw CodexAdvisorError.timedOut
        }

        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrStr = String(data: stderrData, encoding: .utf8) ?? ""

        guard proc.terminationStatus == 0 else {
            throw CodexAdvisorError.processFailed(proc.terminationStatus, stderrStr)
        }

        guard let outData = try? Data(contentsOf: outURL), !outData.isEmpty else {
            throw CodexAdvisorError.invalidOutput("empty output file")
        }

        do {
            return try JSONDecoder().decode(CodexAdvice.self, from: outData)
        } catch {
            let raw = String(data: outData, encoding: .utf8) ?? "<binary>"
            throw CodexAdvisorError.invalidOutput(raw)
        }
    }
}
