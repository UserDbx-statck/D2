import Foundation

struct TelemetryEnemySnapshot: Codable {
    let heroName: String
    let visibleNow: Bool
    let missingSeconds: Double
    let lastSeenZone: String
    let lastSeenX: Float
    let lastSeenY: Float
    let individualRisk: Float
}

struct TelemetryRecord: Codable {
    let wallTimestamp: Double
    let clockTime: Double
    let paused: Bool
    let daytime: Bool
    let localHeroName: String
    let localHeroAlive: Bool
    let localHPPercent: Float
    let localZone: String
    let laneExposure: Float
    let gankRiskScore: Float
    let farmRiskScore: Float
    let riskLevel: Int32
    let missingEnemyCount: Int32
    let trackedEnemyCount: Int32
    let shouldTriggerAI: Bool
    let enemies: [TelemetryEnemySnapshot]
    let codexVerdict: String?
    let codexProbability: Int?
    let codexCalloutZH: String?
}

/// Appends 1 Hz structured telemetry records to a JSONL file during live play or replay playback.
final class TelemetryRecorder {
    let fileURL: URL
    private let queue = DispatchQueue(label: "dota.ganksense.recorder")
    private var lastRecordedClock: Double = -1e9
    private var lastAliveState: Bool = true
    private var fileHandle: FileHandle?

    init(directory: String, prefix: String = "session") throws {
        let dirURL = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = formatter.string(from: Date())
        let url = dirURL.appendingPathComponent("\(prefix)_\(stamp).jsonl")
        FileManager.default.createFile(atPath: url.path, contents: nil)

        self.fileURL = url
        self.fileHandle = try FileHandle(forWritingTo: url)
    }

    deinit {
        try? fileHandle?.close()
    }

    func record(
        match: MatchState,
        report: RiskReport,
        codexAdvice: CodexAdvice? = nil,
        force: Bool = false
    ) {
        queue.async {
            let aliveChanged = (match.localHeroAlive != self.lastAliveState)
            let clockAdvanced = (match.clockTime - self.lastRecordedClock >= 1.0) || (match.clockTime < self.lastRecordedClock)
            guard force || aliveChanged || codexAdvice != nil || clockAdvanced else {
                return
            }

            self.lastRecordedClock = match.clockTime
            self.lastAliveState = match.localHeroAlive

            let enemySnaps = report.enemies.map { e in
                TelemetryEnemySnapshot(
                    heroName: e.heroName,
                    visibleNow: e.visibleNow,
                    missingSeconds: e.missingSeconds,
                    lastSeenZone: e.lastSeenZone,
                    lastSeenX: e.lastSeenX,
                    lastSeenY: e.lastSeenY,
                    individualRisk: e.individualRisk
                )
            }

            let rec = TelemetryRecord(
                wallTimestamp: Date().timeIntervalSince1970,
                clockTime: match.clockTime,
                paused: match.paused,
                daytime: match.daytime,
                localHeroName: match.localHeroName,
                localHeroAlive: match.localHeroAlive,
                localHPPercent: match.localHPPercent,
                localZone: report.localZone,
                laneExposure: report.laneExposure,
                gankRiskScore: report.gankRiskScore,
                farmRiskScore: report.farmRiskScore,
                riskLevel: report.riskLevel.rawValue,
                missingEnemyCount: report.missingEnemyCount,
                trackedEnemyCount: report.trackedEnemyCount,
                shouldTriggerAI: report.shouldTriggerAI,
                enemies: enemySnaps,
                codexVerdict: codexAdvice?.verdict,
                codexProbability: codexAdvice?.gankProbability,
                codexCalloutZH: codexAdvice?.calloutZH
            )

            let encoder = JSONEncoder()
            if let data = try? encoder.encode(rec) {
                var line = data
                line.append(0x0A) // '\n'
                try? self.fileHandle?.write(contentsOf: line)
            }
        }
    }
}

struct GroundTruthEvent {
    let clockTime: Double
    let source: String // "manual", "death", "heavy_hp_drop"
    let zone: String
}

struct EvaluationSummary {
    let threshold: Float
    let totalEvents: Int
    let truePositives: Int
    let falseNegatives: Int
    let falsePositives: Int
    let precision: Double
    let recall: Double
    let f1: Double
    let avgLeadTimeSec: Double
    let missedEvents: [GroundTruthEvent]
    let falseAlarmClocks: [Double]
}

enum ReplayEvaluator {
    static func loadRecords(fromPath path: String) throws -> [TelemetryRecord] {
        let content = try String(contentsOfFile: path, encoding: .utf8)
        let decoder = JSONDecoder()
        var records: [TelemetryRecord] = []
        for line in content.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let data = trimmed.data(using: .utf8),
               let rec = try? decoder.decode(TelemetryRecord.self, from: data) {
                records.append(rec)
            }
        }
        return records.sorted { $0.clockTime < $1.clockTime }
    }

    static func loadManualLabels(fromPath path: String) throws -> [Double] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try JSONDecoder().decode([Double].self, from: data).sorted()
    }

    /// Detects ground-truth gank/danger events from recorded GSI transitions (deaths and sudden heavy HP drops)
    /// and merges them with optional manual replay timestamps.
    static func extractGroundTruthEvents(
        records: [TelemetryRecord],
        manualTimestamps: [Double] = []
    ) -> [GroundTruthEvent] {
        var events: [GroundTruthEvent] = []

        for t in manualTimestamps {
            let nearest = records.min(by: { abs($0.clockTime - t) < abs($1.clockTime - t) })
            events.append(GroundTruthEvent(clockTime: t, source: "manual", zone: nearest?.localZone ?? "Unknown"))
        }

        // Auto-extract from GSI if no manual labels cover that window
        guard records.count >= 2 else {
            return events.sorted { $0.clockTime < $1.clockTime }
        }

        var lastAutoEventClock: Double = -1e9
        for i in 1..<records.count {
            let prev = records[i - 1]
            let curr = records[i]
            if curr.paused || curr.clockTime <= 0 { continue }

            // 1) Local hero death transition
            if prev.localHeroAlive && !curr.localHeroAlive {
                if !hasNearbyEvent(events, clock: curr.clockTime, tolerance: 20.0) {
                    events.append(GroundTruthEvent(clockTime: curr.clockTime, source: "death", zone: prev.localZone))
                    lastAutoEventClock = curr.clockTime
                }
                continue
            }

            // 2) Sudden heavy HP drop (>= 45% within 6s outside base) -> survived gank
            if curr.localHeroAlive && prev.localHeroAlive &&
               !curr.localZone.contains("Base") &&
               curr.clockTime - lastAutoEventClock >= 25.0 {
                // Only inspect historical samples strictly within the 6.0s lookback window.
                var recentPeakHP: Float? = nil
                var j = i - 1
                while j >= 0 && (curr.clockTime - records[j].clockTime) <= 6.0 {
                    if records[j].localHeroAlive {
                        if let currentPeak = recentPeakHP {
                            recentPeakHP = max(currentPeak, records[j].localHPPercent)
                        } else {
                            recentPeakHP = records[j].localHPPercent
                        }
                    }
                    j -= 1
                }
                if let peak = recentPeakHP, peak - curr.localHPPercent >= 0.45 {
                    if !hasNearbyEvent(events, clock: curr.clockTime, tolerance: 20.0) {
                        events.append(GroundTruthEvent(clockTime: curr.clockTime, source: "heavy_hp_drop", zone: curr.localZone))
                        lastAutoEventClock = curr.clockTime
                    }
                }
            }
        }

        return events.sorted { $0.clockTime < $1.clockTime }
    }

    static func evaluate(
        records: [TelemetryRecord],
        events: [GroundTruthEvent],
        threshold: Float = 52.0,
        lookaheadSeconds: Double = 25.0,
        minLeadSeconds: Double = 1.0,
        alertMergeWindow: Double = 20.0
    ) -> EvaluationSummary {
        // Merge consecutive alert frames into distinct alert episodes
        var alertEpisodes: [Double] = []
        var lastAlertClock: Double = -1e9
        for r in records {
            if r.paused || !r.localHeroAlive { continue }
            if r.gankRiskScore >= threshold {
                if r.clockTime - lastAlertClock >= alertMergeWindow {
                    alertEpisodes.append(r.clockTime)
                    lastAlertClock = r.clockTime
                }
            }
        }

        var tp = 0
        var fn = 0
        var leadTimes: [Double] = []
        var missed: [GroundTruthEvent] = []
        var matchedAlertIndices = Set<Int>()

        for ev in events {
            let winStart = ev.clockTime - lookaheadSeconds
            let winEnd = ev.clockTime - minLeadSeconds

            // Find earliest raw alert frame in lookahead window for lead time
            let matchingFrames = records.filter {
                !$0.paused && $0.localHeroAlive &&
                $0.gankRiskScore >= threshold &&
                $0.clockTime >= winStart && $0.clockTime <= winEnd
            }

            if let firstHit = matchingFrames.first {
                tp += 1
                leadTimes.append(ev.clockTime - firstHit.clockTime)
                for (idx, epClock) in alertEpisodes.enumerated() {
                    if epClock >= winStart - alertMergeWindow && epClock <= ev.clockTime {
                        matchedAlertIndices.insert(idx)
                    }
                }
            } else {
                fn += 1
                missed.append(ev)
            }
        }

        var falseAlarms: [Double] = []
        for (idx, epClock) in alertEpisodes.enumerated() {
            if !matchedAlertIndices.contains(idx) {
                falseAlarms.append(epClock)
            }
        }

        let fp = falseAlarms.count
        let precision = (tp + fp) > 0 ? Double(tp) / Double(tp + fp) : 1.0
        let recall = (tp + fn) > 0 ? Double(tp) / Double(tp + fn) : 1.0
        let f1 = (precision + recall) > 0 ? (2.0 * precision * recall) / (precision + recall) : 0.0
        let avgLead = leadTimes.isEmpty ? 0.0 : (leadTimes.reduce(0, +) / Double(leadTimes.count))

        return EvaluationSummary(
            threshold: threshold,
            totalEvents: events.count,
            truePositives: tp,
            falseNegatives: fn,
            falsePositives: fp,
            precision: precision,
            recall: recall,
            f1: f1,
            avgLeadTimeSec: avgLead,
            missedEvents: missed,
            falseAlarmClocks: falseAlarms
        )
    }

    static func printReport(
        records: [TelemetryRecord],
        events: [GroundTruthEvent],
        threshold: Float,
        lookaheadSeconds: Double
    ) {
        let summary = evaluate(
            records: records,
            events: events,
            threshold: threshold,
            lookaheadSeconds: lookaheadSeconds
        )

        print("========== DotaGankSense 录像回测报告 ==========")
        print(String(format: "记录帧数: %d | 真实危险事件: %d | 预警阈值: %.0f | 前瞻窗口: %.0fs",
                     records.count, summary.totalEvents, summary.threshold, lookaheadSeconds))
        print(String(format: "命中(TP): %d | 漏报(FN): %d | 误报(FP): %d",
                     summary.truePositives, summary.falseNegatives, summary.falsePositives))
        print(String(format: "精确率(Precision): %.1f%% | 召回率(Recall): %.1f%% | F1: %.1f%% | 平均提前预警: %.1fs",
                     summary.precision * 100, summary.recall * 100, summary.f1 * 100, summary.avgLeadTimeSec))

        if !summary.missedEvents.isEmpty {
            print("\n[漏报事件详情 (FN)]")
            for m in summary.missedEvents {
                print(String(format: "  - t=%.0fs (%@) 区域=%@", m.clockTime, m.source, m.zone))
            }
        }
        if !summary.falseAlarmClocks.isEmpty {
            print("\n[误报时间点 (FP)]")
            for t in summary.falseAlarmClocks {
                print(String(format: "  - t=%.0fs 触发预警但后续 %.0fs 内未发生 Gank/阵亡", t, lookaheadSeconds))
            }
        }

        print("\n[多阈值扫描建议 (Threshold Sweep)]")
        print("  阈值  |  TP  |  FN  |  FP  | Precision | Recall |   F1   | 提前量")
        for th: Float in [40, 50, 60, 70, 80] {
            let s = evaluate(records: records, events: events, threshold: th, lookaheadSeconds: lookaheadSeconds)
            print(String(format: "   %2.0f   |  %2d  |  %2d  |  %2d  |   %5.1f%%  | %5.1f%% | %5.1f%% | %4.1fs",
                         th, s.truePositives, s.falseNegatives, s.falsePositives,
                         s.precision * 100, s.recall * 100, s.f1 * 100, s.avgLeadTimeSec))
        }
        print("================================================")
    }

    private static func hasNearbyEvent(_ events: [GroundTruthEvent], clock: Double, tolerance: Double) -> Bool {
        return events.contains { abs($0.clockTime - clock) <= tolerance }
    }
}
