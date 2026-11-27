import Foundation
import GankCoreCpp

enum RiskLevel: Int32, Codable {
    case low = 0
    case medium = 1
    case high = 2
    case critical = 3

    var labelZH: String {
        switch self {
        case .low: return "低风险"
        case .medium: return "中等警戒"
        case .high: return "高危 Gank"
        case .critical: return "极危撤退"
        }
    }
}

struct SpectatorEnemyInfo: Codable, Equatable {
    let heroID: String
    let alive: Bool
}

struct MatchState: Codable {
    var clockTime: Double = 0
    var paused: Bool = false
    var daytime: Bool = true
    var nightstalkerNight: Bool = false
    var teamIsRadiant: Bool = true
    var isSpectatorMode: Bool = false
    var spectatorEnemies: [SpectatorEnemyInfo] = []
    var localHeroName: String = "Unknown"
    var localHeroAlive: Bool = true
    var localHPPercent: Float = 1.0
    var localManaPercent: Float = 1.0
    var localLevel: Int32 = 1
    var goldTotal: Int32 = 0
    var goldReliable: Int32 = 0
    var goldUnreliable: Int32 = 0
    var hasTPReady: Bool = true
    var hasBKBReady: Bool = false
    var hasEscapeReady: Bool = false
    var hasLocalPos: Bool = false
    var localPosX: Float = 0.5
    var localPosY: Float = 0.5
}

struct EnemyStatus: Codable, Identifiable {
    let id: Int
    let heroName: String
    let everSeen: Bool
    let visibleNow: Bool
    let isDead: Bool
    let hasTemplate: Bool
    let confidence: Float
    let lastSeenX: Float
    let lastSeenY: Float
    let lastSeenClock: Double
    let missingSeconds: Double
    let velocityX: Float
    let velocityY: Float
    let threatWeight: Float
    let estimatedTravelSec: Float
    let individualRisk: Float
    let lastSeenZone: String
}

struct RiskReport: Codable {
    let clockTime: Double
    let gankRiskScore: Float
    let farmRiskScore: Float
    let laneExposure: Float
    let riskLevel: RiskLevel
    let missingEnemyCount: Int32
    let trackedEnemyCount: Int32
    let shouldTriggerAI: Bool
    let localPosX: Float
    let localPosY: Float
    let localZone: String
    let enemies: [EnemyStatus]
}

final class GankEngineWrapper {
    private let handle: OpaquePointer
    private let lock = NSLock()

    init() {
        guard let ptr = gank_engine_create() else {
            fatalError("Failed to allocate GankEngine")
        }
        self.handle = ptr
    }

    deinit {
        gank_engine_destroy(handle)
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        gank_engine_reset(handle)
    }

    func clearEnemies() {
        lock.lock()
        defer { lock.unlock() }
        gank_engine_clear_enemies(handle)
    }

    @discardableResult
    func registerEnemy(slot: Int32, name: String, threatWeight: Float, rgba: [UInt8]? = nil, width: Int32 = 0, height: Int32 = 0) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return name.withCString { cName in
            if let rgba = rgba, width > 0, height > 0 {
                return rgba.withUnsafeBufferPointer { buf in
                    gank_engine_register_enemy(handle, slot, cName, threatWeight, buf.baseAddress, width, height)
                }
            } else {
                return gank_engine_register_enemy(handle, slot, cName, threatWeight, nil, 0, 0)
            }
        }
    }

    @discardableResult
    func registerLocalTemplate(rgba: [UInt8], width: Int32, height: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return rgba.withUnsafeBufferPointer { buf in
            gank_engine_register_local_template(handle, buf.baseAddress, width, height)
        }
    }

    @discardableResult
    func processMinimapRGBA(
        rgba: [UInt8],
        width: Int32,
        height: Int32,
        strideBytes: Int32,
        clockTime: Double,
        paused: Bool,
        threshold: Float
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return rgba.withUnsafeBufferPointer { buf in
            gank_engine_process_minimap_rgba(handle, buf.baseAddress, width, height, strideBytes, clockTime, paused, threshold)
        }
    }

    @discardableResult
    func observeEnemy(
        slot: Int32,
        visible: Bool,
        normX: Float,
        normY: Float,
        confidence: Float,
        clockTime: Double,
        paused: Bool
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gank_engine_observe_enemy(handle, slot, visible, normX, normY, confidence, clockTime, paused)
    }

    @discardableResult
    func setEnemyAlive(
        slot: Int32,
        alive: Bool,
        teamIsRadiant: Bool,
        clockTime: Double
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gank_engine_set_enemy_alive(handle, slot, alive, teamIsRadiant, clockTime)
    }

    func evaluate(state: MatchState, aiCooldownSeconds: Double) -> RiskReport? {
        lock.lock()
        defer { lock.unlock() }

        var snap = GankMatchSnapshot(
            clock_time: state.clockTime,
            paused: state.paused,
            daytime: state.daytime,
            nightstalker_night: state.nightstalkerNight,
            team_is_radiant: state.teamIsRadiant,
            local_hero_alive: state.localHeroAlive,
            local_hp_percent: state.localHPPercent,
            local_mana_percent: state.localManaPercent,
            local_level: state.localLevel,
            has_tp_ready: state.hasTPReady,
            has_bkb_ready: state.hasBKBReady,
            has_escape_ready: state.hasEscapeReady,
            has_local_pos: state.hasLocalPos,
            local_pos_x: state.localPosX,
            local_pos_y: state.localPosY
        )

        var raw = GankAssessment()
        guard gank_engine_evaluate(handle, &snap, aiCooldownSeconds, &raw) else {
            return nil
        }

        let localZone = withUnsafePointer(to: raw.local_zone) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(GANK_ZONE_CAP)) {
                String(cString: $0)
            }
        }

        var enemyList: [EnemyStatus] = []
        withUnsafePointer(to: raw.enemies) { tuplePtr in
            tuplePtr.withMemoryRebound(to: GankEnemyReport.self, capacity: Int(GANK_MAX_ENEMIES)) { arr in
                for i in 0..<Int(GANK_MAX_ENEMIES) {
                    let e = arr[i]
                    let name = withUnsafePointer(to: e.hero_name) { p in
                        p.withMemoryRebound(to: CChar.self, capacity: Int(GANK_NAME_CAP)) { String(cString: $0) }
                    }
                    if name.isEmpty { continue }
                    let zone = withUnsafePointer(to: e.last_seen_zone) { p in
                        p.withMemoryRebound(to: CChar.self, capacity: Int(GANK_ZONE_CAP)) { String(cString: $0) }
                    }
                    enemyList.append(EnemyStatus(
                        id: i,
                        heroName: name,
                        everSeen: e.ever_seen,
                        visibleNow: e.visible_now,
                        isDead: e.is_dead,
                        hasTemplate: e.has_template,
                        confidence: e.confidence,
                        lastSeenX: e.last_seen_x,
                        lastSeenY: e.last_seen_y,
                        lastSeenClock: e.last_seen_clock,
                        missingSeconds: e.missing_seconds,
                        velocityX: e.velocity_x,
                        velocityY: e.velocity_y,
                        threatWeight: e.threat_weight,
                        estimatedTravelSec: e.estimated_travel_sec,
                        individualRisk: e.individual_risk,
                        lastSeenZone: zone
                    ))
                }
            }
        }

        return RiskReport(
            clockTime: state.clockTime,
            gankRiskScore: raw.gank_risk_score,
            farmRiskScore: raw.farm_risk_score,
            laneExposure: raw.lane_exposure,
            riskLevel: RiskLevel(rawValue: Int32(raw.risk_level.rawValue)) ?? .low,
            missingEnemyCount: raw.missing_enemy_count,
            trackedEnemyCount: raw.tracked_enemy_count,
            shouldTriggerAI: raw.should_trigger_ai,
            localPosX: raw.local_pos_x,
            localPosY: raw.local_pos_y,
            localZone: localZone,
            enemies: enemyList
        )
    }

    func markAIDispatched(clockTime: Double) {
        lock.lock()
        defer { lock.unlock() }
        gank_engine_mark_ai_dispatched(handle, clockTime)
    }
}
