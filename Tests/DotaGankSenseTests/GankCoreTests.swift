import XCTest
import GankCoreCpp

final class GankCoreTests: XCTestCase {
    func testZoneClassification() {
        var buf = [CChar](repeating: 0, count: Int(GANK_ZONE_CAP))

        gank_classify_minimap_zone(0.10, 0.90, &buf, buf.count)
        XCTAssertEqual(String(cString: buf), "Radiant Base")

        gank_classify_minimap_zone(0.90, 0.10, &buf, buf.count)
        XCTAssertEqual(String(cString: buf), "Dire Base")

        gank_classify_minimap_zone(0.50, 0.50, &buf, buf.count)
        XCTAssertEqual(String(cString: buf), "Mid River")
    }

    func testDisappearanceAndPauseFreeze() {
        guard let engine = gank_engine_create() else {
            XCTFail("Engine allocation failed")
            return
        }
        defer { gank_engine_destroy(engine) }

        XCTAssertTrue("Spirit Breaker".withCString {
            gank_engine_register_enemy(engine, 0, $0, 1.5, nil, 0, 0)
        })

        // Seen at mid at t=500
        XCTAssertTrue(gank_engine_observe_enemy(engine, 0, true, 0.50, 0.50, 0.95, 500.0, false))
        // Disappears at t=515
        XCTAssertTrue(gank_engine_observe_enemy(engine, 0, false, 0.0, 0.0, 0.0, 515.0, false))
        // Game paused at t=540 -> missing_seconds should stay frozen at 15.0
        XCTAssertTrue(gank_engine_observe_enemy(engine, 0, false, 0.0, 0.0, 0.0, 540.0, true))

        var snap = GankMatchSnapshot(
            clock_time: 540.0,
            paused: true,
            daytime: true,
            nightstalker_night: false,
            team_is_radiant: true,
            local_hero_alive: true,
            local_hp_percent: 0.7,
            local_mana_percent: 0.7,
            local_level: 10,
            has_tp_ready: true,
            has_bkb_ready: false,
            has_escape_ready: false,
            has_local_pos: true,
            local_pos_x: 0.85,
            local_pos_y: 0.65
        )
        var out = GankAssessment()
        XCTAssertTrue(gank_engine_evaluate(engine, &snap, 12.0, &out))
        XCTAssertEqual(out.enemies.0.missing_seconds, 15.0, accuracy: 0.01)
        XCTAssertFalse(out.should_trigger_ai, "Paused match must not trigger AI calls")
    }

    func testRiskEscalationWhenMultipleMissing() {
        guard let engine = gank_engine_create() else {
            XCTFail("Engine allocation failed")
            return
        }
        defer { gank_engine_destroy(engine) }

        let names = ["Spirit Breaker", "Bounty Hunter", "Earthshaker"]
        for (idx, name) in names.enumerated() {
            XCTAssertTrue(name.withCString {
                gank_engine_register_enemy(engine, Int32(idx), $0, 1.4, nil, 0, 0)
            })
            XCTAssertTrue(gank_engine_observe_enemy(engine, Int32(idx), true, 0.55, 0.55, 0.9, 600.0, false))
        }

        var snap = GankMatchSnapshot(
            clock_time: 600.0,
            paused: false,
            daytime: false,
            nightstalker_night: false,
            team_is_radiant: true,
            local_hero_alive: true,
            local_hp_percent: 0.50,
            local_mana_percent: 0.50,
            local_level: 11,
            has_tp_ready: false,
            has_bkb_ready: false,
            has_escape_ready: false,
            has_local_pos: true,
            local_pos_x: 0.88,
            local_pos_y: 0.60
        )

        var visibleReport = GankAssessment()
        XCTAssertTrue(gank_engine_evaluate(engine, &snap, 12.0, &visibleReport))

        // All 3 vanish for 16 seconds
        for idx in 0..<3 {
            XCTAssertTrue(gank_engine_observe_enemy(engine, Int32(idx), false, 0, 0, 0, 616.0, false))
        }
        snap.clock_time = 616.0

        var missingReport = GankAssessment()
        XCTAssertTrue(gank_engine_evaluate(engine, &snap, 12.0, &missingReport))

        XCTAssertEqual(missingReport.missing_enemy_count, 3)
        XCTAssertGreaterThan(missingReport.gank_risk_score, visibleReport.gank_risk_score + 35.0)
        XCTAssertGreaterThanOrEqual(missingReport.risk_level.rawValue, GANK_RISK_HIGH.rawValue)
        XCTAssertTrue(missingReport.should_trigger_ai)
    }

    func testInvalidInputsRejected() {
        guard let engine = gank_engine_create() else {
            XCTFail("Engine allocation failed")
            return
        }
        defer { gank_engine_destroy(engine) }

        XCTAssertFalse(gank_engine_register_enemy(engine, -1, "Bad", 1.0, nil, 0, 0))
        XCTAssertFalse(gank_engine_register_enemy(engine, 99, "Bad", 1.0, nil, 0, 0))
        XCTAssertFalse(gank_engine_process_minimap_rgba(engine, nil, 100, 100, 400, 10.0, false, 0.7))
    }

    func testDeadEnemyExcludedFromRiskAndRespawnResetsToFountain() {
        guard let engine = gank_engine_create() else {
            XCTFail("Engine allocation failed")
            return
        }
        defer { gank_engine_destroy(engine) }

        XCTAssertTrue("Spirit Breaker".withCString {
            gank_engine_register_enemy(engine, 0, $0, 1.5, nil, 0, 0)
        })
        XCTAssertTrue(gank_engine_observe_enemy(engine, 0, true, 0.55, 0.55, 0.9, 600.0, false))
        XCTAssertTrue(gank_engine_observe_enemy(engine, 0, false, 0, 0, 0, 616.0, false))

        var snap = GankMatchSnapshot(
            clock_time: 616.0,
            paused: false,
            daytime: false,
            nightstalker_night: false,
            team_is_radiant: true,
            local_hero_alive: true,
            local_hp_percent: 0.65,
            local_mana_percent: 0.7,
            local_level: 11,
            has_tp_ready: true,
            has_bkb_ready: false,
            has_escape_ready: false,
            has_local_pos: true,
            local_pos_x: 0.85,
            local_pos_y: 0.65
        )
        var aliveMissing = GankAssessment()
        XCTAssertTrue(gank_engine_evaluate(engine, &snap, 12.0, &aliveMissing))
        XCTAssertEqual(aliveMissing.missing_enemy_count, 1)
        XCTAssertGreaterThan(aliveMissing.gank_risk_score, 10.0)

        // Mark enemy DEAD -> excluded from missing count and risk score
        XCTAssertTrue(gank_engine_set_enemy_alive(engine, 0, false, true, 617.0))
        snap.clock_time = 617.0
        var deadReport = GankAssessment()
        XCTAssertTrue(gank_engine_evaluate(engine, &snap, 12.0, &deadReport))
        XCTAssertTrue(deadReport.enemies.0.is_dead)
        XCTAssertEqual(deadReport.missing_enemy_count, 0)
        XCTAssertEqual(deadReport.gank_risk_score, 0.0, accuracy: 0.01)

        // Mark enemy RESPAWNED -> last_seen reset to Dire Base (0.88, 0.12)
        XCTAssertTrue(gank_engine_set_enemy_alive(engine, 0, true, true, 650.0))
        snap.clock_time = 650.0
        var respawnReport = GankAssessment()
        XCTAssertTrue(gank_engine_evaluate(engine, &snap, 12.0, &respawnReport))
        XCTAssertFalse(respawnReport.enemies.0.is_dead)
        XCTAssertEqual(respawnReport.enemies.0.last_seen_x, 0.88, accuracy: 0.01)
        XCTAssertEqual(respawnReport.enemies.0.last_seen_y, 0.12, accuracy: 0.01)
    }

    func testClearEnemiesRemovesStaleSlots() {
        guard let engine = gank_engine_create() else {
            XCTFail("Engine allocation failed")
            return
        }
        defer { gank_engine_destroy(engine) }

        for (i, name) in ["axe", "pudge", "nevermore", "lina", "morphling"].enumerated() {
            XCTAssertTrue(name.withCString { gank_engine_register_enemy(engine, Int32(i), $0, 1.0, nil, 0, 0) })
        }
        // Shrink roster to 1 hero after clearing
        gank_engine_clear_enemies(engine)
        XCTAssertTrue("axe".withCString { gank_engine_register_enemy(engine, 0, $0, 1.0, nil, 0, 0) })

        var snap = GankMatchSnapshot(
            clock_time: 100.0, paused: false, daytime: true, nightstalker_night: false,
            team_is_radiant: true, local_hero_alive: true, local_hp_percent: 1.0,
            local_mana_percent: 1.0, local_level: 5, has_tp_ready: true,
            has_bkb_ready: false, has_escape_ready: false, has_local_pos: true,
            local_pos_x: 0.5, local_pos_y: 0.5
        )
        var out = GankAssessment()
        XCTAssertTrue(gank_engine_evaluate(engine, &snap, 12.0, &out))
        XCTAssertEqual(out.tracked_enemy_count, 1)
    }
}
