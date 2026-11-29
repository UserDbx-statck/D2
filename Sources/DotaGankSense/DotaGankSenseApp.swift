import AppKit
import Foundation

final class LiveCoordinator: @unchecked Sendable {
    private let config: AppConfig
    private let engine = GankEngineWrapper()
    private var gsiServer: GSIServer?
    private var capture: MinimapCapture?
    private var topBarCapture: MinimapCapture?
    private let topBarDetector: TopBarDetector
    private let timingAdvisor: TimingAdvisor
    private var codexAdvisor: CodexAdvisor?
    private var recorder: TelemetryRecorder?
    private let overlay = OverlayWindowController()
    private let voice = VoiceNotifier()

    private let stateQueue = DispatchQueue(label: "dota.ganksense.coordinator")
    private let frameGateLock = NSLock()
    private var isProcessingMinimap = false
    private var lastUIUpdateWallTime: TimeInterval = 0
    private var lastUIRiskLevel: RiskLevel = .low
    private let sessionStartWallTime: TimeInterval = Date().timeIntervalSince1970
    private var lastGSIPacketWallTime: TimeInterval = 0
    private var currentMatch = MatchState()
    private var activeEnemyIDs: [String] = []
    private var aiInFlight = false

    init(config: AppConfig) {
        self.config = config
        HeroIconCache.shared.baseDirectory = config.heroTemplateDir
        self.topBarDetector = TopBarDetector(saturationThreshold: config.deadPortraitSaturationThreshold)
        self.timingAdvisor = TimingAdvisor(unreliableGoldThreshold: config.unreliableGoldWarnThreshold)
        self.currentMatch.teamIsRadiant = config.teamIsRadiant
        configureTemplates()
        configureCodex()
        overlay.model.onMarkRoshanKilled = { [weak self] in
            self?.stateQueue.async {
                guard let self = self else { return }
                self.timingAdvisor.markRoshanKilled(at: self.currentMatch.clockTime)
                let text = self.timingAdvisor.roshanStatus?.summaryText(currentClock: self.currentMatch.clockTime)
                print("[Roshan] Marked killed at \(Int(self.currentMatch.clockTime))s")
                DispatchQueue.main.async {
                    self.overlay.model.roshanText = text
                }
            }
        }
        overlay.model.onClearRoshan = { [weak self] in
            self?.stateQueue.async {
                self?.timingAdvisor.clearRoshan()
                DispatchQueue.main.async {
                    self?.overlay.model.roshanText = nil
                }
            }
        }
        if config.recordTelemetry {
            do {
                let rec = try TelemetryRecorder(directory: config.telemetryLogDir)
                self.recorder = rec
                print("[Recorder] Recording telemetry JSONL to: \(rec.fileURL.path)")
            } catch {
                print("[Recorder] Failed to open log file: \(error.localizedDescription)")
            }
        }
    }

    private func configureTemplates() {
        let baseDir = URL(fileURLWithPath: config.heroTemplateDir)
        for (idx, enemy) in config.enemies.prefix(5).enumerated() {
            var loaded: RGBAImage? = nil
            if let file = enemy.templateFile {
                let path = file.hasPrefix("/") ? file : baseDir.appendingPathComponent(file).path
                loaded = TemplateLoader.loadRGBA(fromPath: path, targetSize: config.templateIconSize)
            }
            if let img = loaded {
                engine.registerEnemy(
                    slot: Int32(idx),
                    name: enemy.name,
                    threatWeight: enemy.threatWeight,
                    rgba: img.rgba,
                    width: Int32(img.width),
                    height: Int32(img.height)
                )
                print("[Init] Loaded enemy template: \(enemy.name) (\(img.width)x\(img.height))")
            } else {
                engine.registerEnemy(slot: Int32(idx), name: enemy.name, threatWeight: enemy.threatWeight)
                print("[Init] Registered enemy without template (missing PNG): \(enemy.name)")
            }
        }

        if let localFile = config.localHeroTemplateFile {
            let path = localFile.hasPrefix("/") ? localFile : baseDir.appendingPathComponent(localFile).path
            if let img = TemplateLoader.loadRGBA(fromPath: path, targetSize: config.templateIconSize) {
                engine.registerLocalTemplate(rgba: img.rgba, width: Int32(img.width), height: Int32(img.height))
                print("[Init] Loaded local hero template (\(img.width)x\(img.height))")
            }
        }
    }

    private func configureCodex() {
        guard config.codexEnabled else {
            print("[Init] Codex advisor disabled by config.")
            return
        }
        if let path = config.resolveCodexExecutable() {
            do {
                self.codexAdvisor = try CodexAdvisor(
                    executablePath: path,
                    model: config.codexModel,
                    timeoutSeconds: config.codexTimeoutSeconds
                )
                print("[Init] Codex CLI ready: \(path)")
            } catch {
                print("[Init] Failed to initialize CodexAdvisor: \(error.localizedDescription)")
            }
        } else {
            print("[Init] Warning: `codex` CLI not found; running with deterministic C++ risk engine only.")
        }
    }

    func start() {
        if config.overlayEnabled || config.minimapOverlayEnabled {
            overlay.show(
                showHUD: config.overlayEnabled,
                hudWindowMode: config.hudWindowMode,
                hudAlwaysOnTop: config.hudAlwaysOnTop,
                showMiniRadarInHUD: config.hudMiniRadarEnabled,
                showMinimapGhostOverlay: config.minimapOverlayEnabled,
                minimapROI: config.minimapROI
            )
        }

        let server = GSIServer(port: config.gsiPort, defaultRadiant: config.teamIsRadiant) { [weak self] state in
            self?.handleGSIUpdate(state)
        }
        do {
            try server.start()
            self.gsiServer = server
            print("[GSI] Listening on http://127.0.0.1:\(config.gsiPort)/")
        } catch {
            print("[GSI] Failed to start server: \(error.localizedDescription)")
        }

        let capturer = MinimapCapture(
            roi: config.minimapROI,
            fps: config.captureFPS,
            captureTargetWindow: config.captureTargetWindow,
            targetWindowName: config.targetWindowName,
            onTargetBounds: { [weak self] bounds, mode in
                guard let self = self else { return }
                print("[Capture] Target attached (\(mode)): \(Int(bounds.origin.x)),\(Int(bounds.origin.y)) \(Int(bounds.width))x\(Int(bounds.height))")
                self.overlay.updateMinimapBounds(windowFrameTopLeft: bounds, roi: self.config.minimapROI)
            },
            onFrame: { [weak self] frame in
                self?.handleMinimapFrame(frame)
            }
        )
        self.capture = capturer
        Task {
            do {
                try await capturer.start()
                print("[Capture] ScreenCaptureKit minimap capture started at \(config.captureFPS) FPS.")
            } catch {
                print("[Capture] ScreenCaptureKit unavailable (check Screen Recording permission): \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.overlay.model.statusLine = "屏幕录制权限未开启，仅运行 GSI"
                }
            }
        }

        if config.topBarDeadDetectionEnabled {
            let topROI = config.enemyTopBarROI ?? (config.teamIsRadiant ? .uncalibratedDefaultDireTopBar : .uncalibratedDefaultRadiantTopBar)
            let tbCapture = MinimapCapture(
                roi: topROI,
                fps: 1.5,
                captureTargetWindow: config.captureTargetWindow,
                targetWindowName: config.targetWindowName,
                onTargetBounds: nil,
                onFrame: { [weak self] strip in
                    self?.handleTopBarFrame(strip)
                }
            )
            self.topBarCapture = tbCapture
            Task {
                do {
                    try await tbCapture.start()
                    print("[TopBar] Enemy dead/respawn detector started at 1.5 FPS.")
                } catch {
                    print("[TopBar] Top-bar capture unavailable: \(error.localizedDescription)")
                }
            }
        }
    }

    private func handleTopBarFrame(_ strip: RGBAImage) {
        stateQueue.async {
            let changes = self.topBarDetector.analyzeStrip(strip)
            for ch in changes {
                self.engine.setEnemyAlive(
                    slot: Int32(ch.slot),
                    alive: !ch.isDead,
                    teamIsRadiant: self.currentMatch.teamIsRadiant,
                    clockTime: self.currentMatch.clockTime
                )
                let heroName = ch.slot < self.config.enemies.count ? self.config.enemies[ch.slot].name : "Enemy#\(ch.slot + 1)"
                if ch.isDead {
                    print("[TopBar] \(heroName) detected DEAD (sat=\(String(format: "%.2f", ch.meanSaturation)))")
                } else {
                    print("[TopBar] \(heroName) detected RESPAWNED (sat=\(String(format: "%.2f", ch.meanSaturation)))")
                    if self.config.voiceAlertsEnabled && self.currentMatch.clockTime > 120 {
                        self.voice.speak("\(heroName)已复活，注意TP支援")
                    }
                }
            }
        }
    }

    private func handleGSIUpdate(_ state: MatchState) {
        stateQueue.async {
            self.lastGSIPacketWallTime = Date().timeIntervalSince1970
            self.currentMatch = state
            if state.isSpectatorMode && !state.spectatorEnemies.isEmpty {
                self.syncSpectatorEnemyRoster(state)
            }
            self.evaluateAndDispatch(latestFrame: nil)
        }
    }

    private func syncSpectatorEnemyRoster(_ state: MatchState) {
        let newIDs = state.spectatorEnemies.map { $0.heroID }
        if newIDs != activeEnemyIDs {
            activeEnemyIDs = newIDs
            engine.clearEnemies()
            let baseDir = URL(fileURLWithPath: config.heroTemplateDir)
            for (idx, enemy) in state.spectatorEnemies.prefix(5).enumerated() {
                let pngPath = baseDir.appendingPathComponent("\(enemy.heroID).png").path
                let weight = HeroLocalization.defaultThreatWeight(for: enemy.heroID)
                if let img = TemplateLoader.loadRGBA(fromPath: pngPath, targetSize: config.templateIconSize) {
                    engine.registerEnemy(
                        slot: Int32(idx),
                        name: enemy.heroID,
                        threatWeight: weight,
                        rgba: img.rgba,
                        width: Int32(img.width),
                        height: Int32(img.height)
                    )
                } else {
                    engine.registerEnemy(slot: Int32(idx), name: enemy.heroID, threatWeight: weight)
                }
            }
            let zhList = newIDs.map { HeroLocalization.displayNameZH($0) }.joined(separator: ", ")
            print("[Replay] Synced enemy roster from GSI (\(state.teamIsRadiant ? "Dire" : "Radiant")): \(zhList)")
        }
        // Sync exact alive/dead state from Replay GSI directly
        for (idx, enemy) in state.spectatorEnemies.prefix(5).enumerated() {
            engine.setEnemyAlive(
                slot: Int32(idx),
                alive: enemy.alive,
                teamIsRadiant: state.teamIsRadiant,
                clockTime: state.clockTime
            )
        }
    }

    private func handleMinimapFrame(_ frame: RGBAImage) {
        frameGateLock.lock()
        if isProcessingMinimap {
            frameGateLock.unlock()
            return // drop frame under backpressure to keep game & CPU smooth
        }
        isProcessingMinimap = true
        frameGateLock.unlock()

        stateQueue.async {
            defer {
                self.frameGateLock.lock()
                self.isProcessingMinimap = false
                self.frameGateLock.unlock()
            }
            // When GSI is disabled/absent (> 3s without packets), advance clockTime using local wall clock
            // so minimap disappearance timers (missing_seconds) and ghost badges still work smoothly.
            let nowWall = Date().timeIntervalSince1970
            if nowWall - self.lastGSIPacketWallTime > 3.0 {
                self.currentMatch.clockTime = max(1.0, nowWall - self.sessionStartWallTime)
                self.currentMatch.paused = false
            }
            let snap = self.currentMatch
            _ = self.engine.processMinimapRGBA(
                rgba: frame.rgba,
                width: Int32(frame.width),
                height: Int32(frame.height),
                strideBytes: Int32(frame.width * 4),
                clockTime: snap.clockTime,
                paused: snap.paused,
                threshold: self.config.matchThreshold
            )
            self.evaluateAndDispatch(latestFrame: frame)
        }
    }

    private func evaluateAndDispatch(latestFrame: RGBAImage?) {
        guard let report = engine.evaluate(state: currentMatch, aiCooldownSeconds: config.codexCooldownSeconds) else {
            return
        }

        recorder?.record(match: currentMatch, report: report)

        let nextObj = timingAdvisor.nextObjectiveSummary(clockTime: currentMatch.clockTime)
        let roshSummary = timingAdvisor.roshanStatus?.summaryText(currentClock: currentMatch.clockTime)
        let timingAlerts = config.rhythmRemindersEnabled ? timingAdvisor.evaluate(match: currentMatch, report: report) : []
        for alert in timingAlerts {
            print("[Timing] \(alert.messageZH)")
            if config.voiceAlertsEnabled {
                voice.speak(alert.messageZH)
            }
        }

        let unreliableGold = currentMatch.goldUnreliable
        let localHeroZH = HeroLocalization.displayNameZH(currentMatch.localHeroName)
        let rosterHint: String? = currentMatch.isSpectatorMode
            ? (currentMatch.spectatorEnemies.isEmpty ? "录像模式：暂未收到敌方阵容" : "录像阵容已自动同步")
            : nil
        let latestTimingMsg = timingAlerts.last?.messageZH

        // Throttle SwiftUI / transparent NSPanel redraws to <= 2 Hz (or immediate on risk escalation)
        // to avoid forcing macOS WindowServer to re-composite the Dota 2 Metal surface on every tick.
        let nowWall = Date().timeIntervalSince1970
        let riskEscalated = report.riskLevel.rawValue > lastUIRiskLevel.rawValue
        if (nowWall - lastUIUpdateWallTime) >= 0.50 || riskEscalated || latestTimingMsg != nil {
            lastUIUpdateWallTime = nowWall
            lastUIRiskLevel = report.riskLevel
            DispatchQueue.main.async {
                self.overlay.model.report = report
                self.overlay.model.localHeroNameZH = localHeroZH
                self.overlay.model.rosterHint = rosterHint
                self.overlay.model.unreliableGold = unreliableGold
                self.overlay.model.nextObjectiveText = nextObj
                self.overlay.model.roshanText = roshSummary
                if let msg = latestTimingMsg {
                    self.overlay.model.latestTimingAlert = msg
                }
            }
        }

        if report.shouldTriggerAI, !aiInFlight, let advisor = codexAdvisor {
            aiInFlight = true
            engine.markAIDispatched(clockTime: currentMatch.clockTime)
            let matchCopy = currentMatch

            var tempImagePath: String? = nil
            if config.codexAttachMinimapImage, let frame = latestFrame {
                let path = FileManager.default.temporaryDirectory
                    .appendingPathComponent("DotaGankSense/minimap_\(Int(Date().timeIntervalSince1970)).png").path
                if TemplateLoader.writePNG(image: frame, toPath: path) {
                    tempImagePath = path
                }
            }

            DispatchQueue.main.async {
                self.overlay.model.isAnalyzingAI = true
            }

            Task {
                defer {
                    if let p = tempImagePath { try? FileManager.default.removeItem(atPath: p) }
                    self.stateQueue.async { self.aiInFlight = false }
                    DispatchQueue.main.async { self.overlay.model.isAnalyzingAI = false }
                }
                do {
                    let advice = try await advisor.analyze(match: matchCopy, report: report, minimapImagePath: tempImagePath)
                    print("[Codex] \(advice.verdict) (\(advice.gankProbability)%): \(advice.calloutZH)")
                    self.recorder?.record(match: matchCopy, report: report, codexAdvice: advice, force: true)
                    DispatchQueue.main.async {
                        self.overlay.model.advice = advice
                    }
                    if self.config.voiceAlertsEnabled && advice.verdict != "SAFE" {
                        self.voice.speak(advice.calloutZH)
                    }
                } catch {
                    print("[Codex] Error: \(error.localizedDescription)")
                }
            }
        } else if config.voiceAlertsEnabled && report.riskLevel == .critical && codexAdvisor == nil {
            voice.speak("注意撤退，多名敌方消失，当前收线风险极高")
        }
    }
}

func printUsage() {
    print("""
    DotaGankSense (macOS Swift + C++20 + Local Codex CLI)

    Usage:
      DotaGankSense --run [--config path/to/config.json]
      DotaGankSense --simulate [--test-codex] [--config path/to/config.json]
      DotaGankSense --eval path/to/session.jsonl [--labels ganks.json] [--threshold 52] [--window 25]
      DotaGankSense --write-config path/to/config.json
      DotaGankSense --write-gsi-cfg path/to/gamestate_integration_ganksense.cfg [--port 3001]
      DotaGankSense --help
    """)
}

@main
struct DotaGankSenseCLI {
    static func main() async {
        let args = CommandLine.arguments
        if args.contains("--help") || args.contains("-h") || args.count == 1 {
            printUsage()
            return
        }

        var config = AppConfig()
        if let idx = args.firstIndex(of: "--config"), idx + 1 < args.count {
            let path = args[idx + 1]
            do {
                config = try AppConfig.load(from: path)
            } catch {
                fputs("Failed to load config from \(path): \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }

        if let idx = args.firstIndex(of: "--write-config"), idx + 1 < args.count {
            let outPath = args[idx + 1]
            do {
                try config.save(to: outPath)
                print("Wrote default config to \(outPath)")
            } catch {
                fputs("Failed to write config: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            return
        }

        if let idx = args.firstIndex(of: "--write-gsi-cfg"), idx + 1 < args.count {
            let outPath = args[idx + 1]
            var port = config.gsiPort
            if let pIdx = args.firstIndex(of: "--port"), pIdx + 1 < args.count, let parsed = UInt16(args[pIdx + 1]) {
                port = parsed
            }
            let content = GSIServer.generateGSIConfig(port: port)
            do {
                let url = URL(fileURLWithPath: outPath)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: url, atomically: true, encoding: .utf8)
                print("Wrote Dota 2 GSI config to \(outPath) (port \(port))")
            } catch {
                fputs("Failed to write GSI config: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            return
        }

        if let idx = args.firstIndex(of: "--eval"), idx + 1 < args.count {
            let logPath = args[idx + 1]
            var threshold: Float = 52.0
            var windowSec: Double = 25.0
            var manualLabels: [Double] = []

            if let tIdx = args.firstIndex(of: "--threshold"), tIdx + 1 < args.count, let v = Float(args[tIdx + 1]) {
                threshold = v
            }
            if let wIdx = args.firstIndex(of: "--window"), wIdx + 1 < args.count, let v = Double(args[wIdx + 1]) {
                windowSec = v
            }
            if let lIdx = args.firstIndex(of: "--labels"), lIdx + 1 < args.count {
                do {
                    manualLabels = try ReplayEvaluator.loadManualLabels(fromPath: args[lIdx + 1])
                } catch {
                    fputs("Failed to load labels JSON: \(error.localizedDescription)\n", stderr)
                    exit(1)
                }
            }

            do {
                let records = try ReplayEvaluator.loadRecords(fromPath: logPath)
                guard !records.isEmpty else {
                    fputs("Error: No valid telemetry records found in \(logPath) (file is empty or contains no parseable JSONL lines).\n", stderr)
                    exit(1)
                }
                let events = ReplayEvaluator.extractGroundTruthEvents(records: records, manualTimestamps: manualLabels)
                ReplayEvaluator.printReport(records: records, events: events, threshold: threshold, lookaheadSeconds: windowSec)
            } catch {
                fputs("Failed to evaluate telemetry log \(logPath): \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            return
        }

        if args.contains("--simulate") {
            let useCodex = args.contains("--test-codex")
            let code = await SimulationMode.run(config: config, invokeCodex: useCodex)
            exit(code)
        }

        if args.contains("--run") {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let coordinator = LiveCoordinator(config: config)
            coordinator.start()
            app.run()
            return
        }

        printUsage()
    }
}
