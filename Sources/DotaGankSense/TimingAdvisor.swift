import Foundation

struct TimingAlert {
    let key: String
    let messageZH: String
    let urgent: Bool
}

struct RoshanStatus {
    let killedAtClock: Double
    let aegisExpiresAt: Double   // +300s (5:00)
    let minRespawnAt: Double     // +480s (8:00)
    let maxRespawnAt: Double     // +660s (11:00)

    func summaryText(currentClock: Double) -> String {
        let aegisLeft = Int(aegisExpiresAt - currentClock)
        let minLeft = Int(minRespawnAt - currentClock)
        let maxLeft = Int(maxRespawnAt - currentClock)
        if maxLeft <= 0 {
            return "肉山已复活"
        }
        if minLeft <= 0 {
            return "肉山复活窗口中 (最晚 \(formatMMSS(maxLeft)))"
        }
        let aegisStr = aegisLeft > 0 ? "盾剩余 \(formatMMSS(aegisLeft)) | " : ""
        return "\(aegisStr)肉山 \(formatMMSS(minLeft))–\(formatMMSS(maxLeft))"
    }

    private func formatMMSS(_ sec: Int) -> String {
        let s = max(0, sec)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Deterministic mid-lane rhythm advisor:
/// - Tracks power/water runes (every 2m), nightfall (every 10m at 5/15/25m), wisdom runes (7/14/21m),
///   Tormentor (20m), and Neutral item tiers (7/17/27/37m).
/// - Monitors unreliable gold risk when gank risk is high.
/// - Tracks manual Roshan kill timestamps (Aegis 5m, respawn window 8-11m).
final class TimingAdvisor {
    private let unreliableGoldThreshold: Int32
    private var firedKeys = Set<String>()
    private var lastGoldWarnClock: Double = -1e9
    private(set) var roshanStatus: RoshanStatus?

    init(unreliableGoldThreshold: Int32 = 1000) {
        self.unreliableGoldThreshold = max(200, unreliableGoldThreshold)
    }

    func reset() {
        firedKeys.removeAll()
        lastGoldWarnClock = -1e9
        roshanStatus = nil
    }

    func markRoshanKilled(at clockTime: Double) {
        guard clockTime >= 0 else { return }
        roshanStatus = RoshanStatus(
            killedAtClock: clockTime,
            aegisExpiresAt: clockTime + 300.0,
            minRespawnAt: clockTime + 480.0,
            maxRespawnAt: clockTime + 660.0
        )
        // Clear previous roshan alert keys so new cycle can notify
        firedKeys = firedKeys.filter { !$0.hasPrefix("roshan_") }
    }

    func clearRoshan() {
        roshanStatus = nil
    }

    /// Evaluates current match clock + risk report and returns any newly triggered rhythm or gold alerts.
    func evaluate(match: MatchState, report: RiskReport) -> [TimingAlert] {
        guard !match.paused, match.clockTime >= 0 else { return [] }
        let t = match.clockTime
        var alerts: [TimingAlert] = []

        // 1) Power / Water Runes every 2 minutes (120s, 240s, 360s...) — warn 12s before
        let nextRuneIdx = Int(floor(t / 120.0)) + 1
        let nextRuneTime = Double(nextRuneIdx * 120)
        if nextRuneIdx >= 1 && nextRuneIdx <= 20 && (nextRuneTime - t) <= 12.0 && (nextRuneTime - t) >= 0.0 {
            let key = "rune_\(nextRuneIdx)"
            if !firedKeys.contains(key) {
                firedKeys.insert(key)
                let label = nextRuneIdx <= 2 ? "圣水符" : "能力符"
                alerts.append(TimingAlert(
                    key: key,
                    messageZH: "12秒后刷\(nextRuneIdx * 2)分钟\(label)，提前推线控河道",
                    urgent: false
                ))
            }
        }

        // 2) Nightfall warnings: Dota 2 turns night at 5:00, 15:00, 25:00, 35:00... (300 + 600*k)
        for nightMin in stride(from: 5, through: 55, by: 10) {
            let nightTime = Double(nightMin * 60)
            if (nightTime - t) <= 15.0 && (nightTime - t) >= 0.0 {
                let key = "night_\(nightMin)"
                if !firedKeys.contains(key) {
                    firedKeys.insert(key)
                    alerts.append(TimingAlert(
                        key: key,
                        messageZH: "15秒后进入\(nightMin)分钟黑夜，视野缩减小心中路被抓",
                        urgent: true
                    ))
                }
            }
        }

        // 3) Wisdom Runes every 7 minutes (420s, 840s, 1260s...) — warn 15s before
        for wisdomMin in stride(from: 7, through: 49, by: 7) {
            let wt = Double(wisdomMin * 60)
            if (wt - t) <= 15.0 && (wt - t) >= 0.0 {
                let key = "wisdom_\(wisdomMin)"
                if !firedKeys.contains(key) {
                    firedKeys.insert(key)
                    alerts.append(TimingAlert(
                        key: key,
                        messageZH: "15秒后刷\(wisdomMin)分钟智慧符，注意边路支援或抢符",
                        urgent: false
                    ))
                }
            }
        }

        // 4) Tormentor at 20:00 — warn 20s before
        if (1200.0 - t) <= 20.0 && (1200.0 - t) >= 0.0 {
            let key = "tormentor_20"
            if !firedKeys.contains(key) {
                firedKeys.insert(key)
                alerts.append(TimingAlert(
                    key: key,
                    messageZH: "20分钟魔方即将刷新，注意团队集合或防偷",
                    urgent: false
                ))
            }
        }

        // 5) Roshan respawn window alert
        if let rosh = roshanStatus {
            if (rosh.minRespawnAt - t) <= 15.0 && (rosh.minRespawnAt - t) >= 0.0 {
                let key = "roshan_min_\(Int(rosh.killedAtClock))"
                if !firedKeys.contains(key) {
                    firedKeys.insert(key)
                    alerts.append(TimingAlert(
                        key: key,
                        messageZH: "15秒后进入肉山最早复活窗口，注意肉山坑视野",
                        urgent: true
                    ))
                }
            }
        }

        // 6) Unreliable Gold Guard: high unreliable gold + high gank risk
        if match.localHeroAlive &&
           match.goldUnreliable >= unreliableGoldThreshold &&
           report.gankRiskScore >= 60.0 &&
           (t - lastGoldWarnClock >= 25.0) {
            lastGoldWarnClock = t
            alerts.append(TimingAlert(
                key: "gold_\(Int(t))",
                messageZH: "手里有\(match.goldUnreliable)不可靠金钱且当前高危，先买件或撤退别送",
                urgent: true
            ))
        }

        return alerts
    }

    /// Returns a concise status string of the next upcoming objective for HUD display.
    func nextObjectiveSummary(clockTime: Double) -> String {
        guard clockTime >= 0 else { return "等待出兵号角" }
        var candidates: [(Double, String)] = []

        let nextRuneTime = Double((Int(floor(clockTime / 120.0)) + 1) * 120)
        let runeMin = Int(nextRuneTime) / 60
        candidates.append((nextRuneTime - clockTime, "\(runeMin):00 \(runeMin <= 4 ? "圣水符" : "能力符")"))

        let nextWisdomTime = Double((Int(floor(clockTime / 420.0)) + 1) * 420)
        candidates.append((nextWisdomTime - clockTime, "\(Int(nextWisdomTime)/60):00 智慧符"))

        for nightMin in stride(from: 5, through: 65, by: 10) {
            let nt = Double(nightMin * 60)
            if nt > clockTime {
                candidates.append((nt - clockTime, "\(nightMin):00 入夜"))
                break
            }
        }
        if clockTime < 1200.0 {
            candidates.append((1200.0 - clockTime, "20:00 魔方"))
        }

        guard let nearest = candidates.min(by: { $0.0 < $1.0 }) else {
            return "常规节奏"
        }
        let sec = max(0, Int(nearest.0))
        return "\(nearest.1) (\(sec / 60):\(String(format: "%02d", sec % 60)))"
    }
}
