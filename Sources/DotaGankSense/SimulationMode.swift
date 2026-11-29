import Foundation

enum SimulationMode {
    /// Runs an offline end-to-end check without Dota 2 installed:
    /// 1) Generates synthetic RGBA hero templates & minimap frames.
    /// 2) Verifies C++ template tracking + fog disappearance + missing_seconds accrual.
    /// 3) Evaluates gank/farm risk escalation.
    /// 4) Optionally invokes local `codex exec` if `invokeCodex == true`.
    static func run(config: AppConfig, invokeCodex: Bool) async -> Int32 {
        print("[Simulate] Starting offline DotaGankSense pipeline verification...")

        let engine = GankEngineWrapper()
        let iconSize: Int32 = 16
        let mapSize: Int32 = 160

        // Create 3 distinct synthetic hero icons (distinct color + geometric pattern)
        let tplSB = makeSyntheticIcon(size: Int(iconSize), r: 40, g: 130, b: 245, pattern: 0)
        let tplSF = makeSyntheticIcon(size: Int(iconSize), r: 235, g: 55, b: 45, pattern: 1)
        let tplBH = makeSyntheticIcon(size: Int(iconSize), r: 235, g: 185, b: 35, pattern: 2)
        let tplLocal = makeSyntheticIcon(size: Int(iconSize), r: 50, g: 225, b: 95, pattern: 3)

        engine.registerEnemy(slot: 0, name: "Spirit Breaker", threatWeight: 1.5, rgba: tplSB, width: iconSize, height: iconSize)
        engine.registerEnemy(slot: 1, name: "Shadow Fiend", threatWeight: 1.15, rgba: tplSF, width: iconSize, height: iconSize)
        engine.registerEnemy(slot: 2, name: "Bounty Hunter", threatWeight: 1.45, rgba: tplBH, width: iconSize, height: iconSize)
        engine.registerLocalTemplate(rgba: tplLocal, width: iconSize, height: iconSize)

        // Frame 1 (t = 600s): all 3 enemies visible in lanes/river, player farming deep bot lane (Radiant)
        var frame1 = makeBackgroundMap(size: Int(mapSize))
        blitIcon(into: &frame1, mapSize: Int(mapSize), icon: tplLocal, iconSize: Int(iconSize), cx: 136, cy: 112)
        blitIcon(into: &frame1, mapSize: Int(mapSize), icon: tplSB, iconSize: Int(iconSize), cx: 52, cy: 48)
        blitIcon(into: &frame1, mapSize: Int(mapSize), icon: tplSF, iconSize: Int(iconSize), cx: 80, cy: 80)
        blitIcon(into: &frame1, mapSize: Int(mapSize), icon: tplBH, iconSize: Int(iconSize), cx: 112, cy: 104)

        let t0 = Date()
        let ok1 = engine.processMinimapRGBA(
            rgba: frame1,
            width: mapSize,
            height: mapSize,
            strideBytes: mapSize * 4,
            clockTime: 600.0,
            paused: false,
            threshold: 0.72
        )
        let ms1 = Date().timeIntervalSince(t0) * 1000.0
        print(String(format: "[Simulate] Frame 1 (multi-scale probe) elapsed: %.2f ms", ms1))

        var match = MatchState()
        match.clockTime = 600.0
        match.daytime = false
        match.teamIsRadiant = true
        match.localHeroName = "juggernaut"
        match.localLevel = 11
        match.localHPPercent = 0.62
        match.hasTPReady = true
        match.hasBKBReady = false
        match.hasEscapeReady = false

        guard ok1, let r1 = engine.evaluate(state: match, aiCooldownSeconds: config.codexCooldownSeconds) else {
            print("[Simulate] FAIL: Frame 1 evaluation failed.")
            return 1
        }
        print(String(format: "[Simulate] t=600s (all visible): gank=%.1f farm=%.1f missing=%d/%d local=%@",
                     r1.gankRiskScore, r1.farmRiskScore, r1.missingEnemyCount, r1.trackedEnemyCount, r1.localZone))

        // Frame 2 (t = 602s): SB & SF move toward bot river before disappearing
        var frame2 = makeBackgroundMap(size: Int(mapSize))
        blitIcon(into: &frame2, mapSize: Int(mapSize), icon: tplLocal, iconSize: Int(iconSize), cx: 138, cy: 110)
        blitIcon(into: &frame2, mapSize: Int(mapSize), icon: tplSB, iconSize: Int(iconSize), cx: 64, cy: 60)
        blitIcon(into: &frame2, mapSize: Int(mapSize), icon: tplSF, iconSize: Int(iconSize), cx: 92, cy: 90)
        // BH already enters fog
        _ = engine.processMinimapRGBA(
            rgba: frame2,
            width: mapSize,
            height: mapSize,
            strideBytes: mapSize * 4,
            clockTime: 602.0,
            paused: false,
            threshold: 0.72
        )

        // Frame 3 (t = 618s): All 3 enemies missing in fog for 16-18s while player pushes deep bot lane
        var frame3 = makeBackgroundMap(size: Int(mapSize))
        blitIcon(into: &frame3, mapSize: Int(mapSize), icon: tplLocal, iconSize: Int(iconSize), cx: 140, cy: 102)
        _ = engine.processMinimapRGBA(
            rgba: frame3,
            width: mapSize,
            height: mapSize,
            strideBytes: mapSize * 4,
            clockTime: 618.0,
            paused: false,
            threshold: 0.72
        )

        match.clockTime = 618.0
        match.localHPPercent = 0.48
        guard let r3 = engine.evaluate(state: match, aiCooldownSeconds: config.codexCooldownSeconds) else {
            print("[Simulate] FAIL: Frame 3 evaluation failed.")
            return 1
        }

        print(String(format: "[Simulate] t=618s (3 missing): gank=%.1f farm=%.1f level=%@ missing=%d/%d triggerAI=%@",
                     r3.gankRiskScore, r3.farmRiskScore, r3.riskLevel.labelZH,
                     r3.missingEnemyCount, r3.trackedEnemyCount, r3.shouldTriggerAI ? "true" : "false"))
        for e in r3.enemies {
            print(String(format: "  - %-15s visible=%@ missing=%4.1fs last_seen=%@ (%.2f,%.2f) sub_risk=%.1f",
                         (e.heroName as NSString).utf8String!,
                         e.visibleNow ? "Y" : "N",
                         e.missingSeconds,
                         e.lastSeenZone,
                         e.lastSeenX,
                         e.lastSeenY,
                         e.individualRisk))
        }

        guard r1.missingEnemyCount == 0, r3.missingEnemyCount == 3, r3.gankRiskScore > r1.gankRiskScore + 30.0, r3.shouldTriggerAI else {
            print("[Simulate] FAIL: Risk escalation did not meet expected thresholds.")
            return 1
        }

        if invokeCodex {
            guard let codexPath = config.resolveCodexExecutable() else {
                print("[Simulate] FAIL: Local `codex` CLI not found.")
                return 1
            }
            print("[Simulate] Invoking local Codex CLI at: \(codexPath)")
            do {
                let advisor = try CodexAdvisor(
                    executablePath: codexPath,
                    model: config.codexModel,
                    timeoutSeconds: config.codexTimeoutSeconds
                )
                let advice = try await advisor.analyze(match: match, report: r3)
                print("[Simulate] Codex verdict: \(advice.verdict) (\(advice.gankProbability)%)")
                print("[Simulate] Farm summary:  \(advice.farmRiskSummary)")
                print("[Simulate] Threats:       \(advice.primaryThreats.joined(separator: ", "))")
                print("[Simulate] Callout (ZH):  \(advice.calloutZH)")
            } catch {
                print("[Simulate] Codex invocation failed: \(error.localizedDescription)")
                return 2
            }
        }

        guard runEvaluatorSelfCheck() else {
            print("[Simulate] FAIL: ReplayEvaluator self-check failed.")
            return 1
        }

        print("[Simulate] PASS.")
        return 0
    }

    private static func runEvaluatorSelfCheck() -> Bool {
        // Synthetic timeline:
        // - t=100..112: high risk alert (72.0), followed by death at t=118 -> 1 TP (lead 18s)
        // - t=200..205: high risk alert (62.0), nothing happens -> 1 FP
        // - t=300..315: low risk (25.0), death at t=318 -> 1 FN
        func makeRec(t: Double, alive: Bool, hp: Float, risk: Float) -> TelemetryRecord {
            return TelemetryRecord(
                wallTimestamp: t,
                clockTime: t,
                paused: false,
                daytime: true,
                localHeroName: "juggernaut",
                localHeroAlive: alive,
                localHPPercent: hp,
                localZone: "Bot Lane",
                laneExposure: 0.75,
                gankRiskScore: risk,
                farmRiskScore: risk,
                riskLevel: risk >= 52 ? 2 : 0,
                missingEnemyCount: risk >= 52 ? 3 : 1,
                trackedEnemyCount: 5,
                shouldTriggerAI: risk >= 52,
                enemies: [],
                codexVerdict: nil,
                codexProbability: nil,
                codexCalloutZH: nil
            )
        }

        let records: [TelemetryRecord] = [
            makeRec(t: 95, alive: true, hp: 0.9, risk: 20),
            makeRec(t: 100, alive: true, hp: 0.85, risk: 72),
            makeRec(t: 110, alive: true, hp: 0.80, risk: 78),
            makeRec(t: 118, alive: false, hp: 0.0, risk: 0),
            makeRec(t: 160, alive: true, hp: 1.0, risk: 10),
            makeRec(t: 200, alive: true, hp: 0.9, risk: 62),
            makeRec(t: 205, alive: true, hp: 0.9, risk: 58),
            makeRec(t: 240, alive: true, hp: 0.9, risk: 15),
            makeRec(t: 300, alive: true, hp: 0.8, risk: 25),
            makeRec(t: 315, alive: true, hp: 0.7, risk: 30),
            makeRec(t: 318, alive: false, hp: 0.0, risk: 0)
        ]

        let events = ReplayEvaluator.extractGroundTruthEvents(records: records)
        let summary = ReplayEvaluator.evaluate(records: records, events: events, threshold: 52.0, lookaheadSeconds: 25.0)
        ReplayEvaluator.printReport(records: records, events: events, threshold: 52.0, lookaheadSeconds: 25.0)

        // Issue #3 boundary check: 0 records and 1 record must not trap
        let emptyEvents = ReplayEvaluator.extractGroundTruthEvents(records: [])
        let singleEvents = ReplayEvaluator.extractGroundTruthEvents(records: [makeRec(t: 100, alive: true, hp: 0.9, risk: 20)])

        // Issue #2 boundary checks: 5s (hit), exact 6s (hit), 10s (no hit) for 90% -> 40% HP drop
        let drop5s = ReplayEvaluator.extractGroundTruthEvents(records: [
            makeRec(t: 100, alive: true, hp: 0.90, risk: 10),
            makeRec(t: 105, alive: true, hp: 0.40, risk: 10)
        ])
        let drop6s = ReplayEvaluator.extractGroundTruthEvents(records: [
            makeRec(t: 100, alive: true, hp: 0.90, risk: 10),
            makeRec(t: 106, alive: true, hp: 0.40, risk: 10)
        ])
        let drop10s = ReplayEvaluator.extractGroundTruthEvents(records: [
            makeRec(t: 100, alive: true, hp: 0.90, risk: 10),
            makeRec(t: 110, alive: true, hp: 0.40, risk: 10)
        ])

        // Overlay geometry check: bottom-left ROI (y=0.74, h=0.26) on 1000x1000 screen maps to Cocoa y=0
        let cocoaRect = OverlayGeometry.cocoaRect(
            for: NormalizedRect(x: 0.0, y: 0.74, width: 0.15, height: 0.26),
            in: CGRect(x: 0, y: 0, width: 1000, height: 1000)
        )
        let geometryOK = abs(cocoaRect.origin.x - 0.0) < 0.01 &&
                         abs(cocoaRect.origin.y - 0.0) < 0.01 &&
                         abs(cocoaRect.width - 150.0) < 0.01 &&
                         abs(cocoaRect.height - 260.0) < 0.01 &&
                         OverlayGeometry.shortHeroTag("Spirit Breaker") == "SB"

        // Windowed-mode geometry check: 1280x720 window at top-left (100, 80) on 1600x1000 screen
        let winRect = OverlayGeometry.cocoaRect(
            for: NormalizedRect(x: 0.0, y: 0.75, width: 0.15, height: 0.25),
            inWindowTopLeft: CGRect(x: 100, y: 80, width: 1280, height: 720),
            screenFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000)
        )
        // topLeftY = 80 + 0.75*720 = 620, height = 180 -> cocoaY = 1000 - 620 - 180 = 200
        let winGeometryOK = abs(winRect.origin.x - 100.0) < 0.01 &&
                            abs(winRect.origin.y - 200.0) < 0.01 &&
                            abs(winRect.width - 192.0) < 0.01 &&
                            abs(winRect.height - 180.0) < 0.01

        // TopBarDetector check: 5-portrait strip where slot 2 turns grayscale (dead) across 2 frames
        let tb = TopBarDetector(saturationThreshold: 0.11)
        let stripAlive = makeTopBarStrip(deadSlots: [])
        let stripSlot2Dead = makeTopBarStrip(deadSlots: [2])
        _ = tb.analyzeStrip(stripAlive)
        let ch1 = tb.analyzeStrip(stripSlot2Dead) // 1st frame: debounced
        let ch2 = tb.analyzeStrip(stripSlot2Dead) // 2nd frame: confirmed dead
        let topBarOK = ch1.isEmpty && ch2.count == 1 && ch2[0].slot == 2 && ch2[0].isDead && tb.isSlotDead(2)

        // TimingAdvisor check: 4:46 nightfall, 5:49 rune, unreliable gold guard, Roshan window
        let advisor = TimingAdvisor(unreliableGoldThreshold: 1000)
        var mNight = MatchState()
        mNight.clockTime = 286.0 // 04:46 -> 14s before 5:00 nightfall
        mNight.goldUnreliable = 1350
        let dummyHighReport = RiskReport(
            clockTime: 286.0, gankRiskScore: 72, farmRiskScore: 75, laneExposure: 0.7,
            riskLevel: .high, missingEnemyCount: 3, trackedEnemyCount: 5, shouldTriggerAI: true,
            localPosX: 0.5, localPosY: 0.5, localZone: "Mid River", enemies: []
        )
        let alertsNight = advisor.evaluate(match: mNight, report: dummyHighReport)
        mNight.clockTime = 349.0 // 05:49 -> 11s before 6:00 power rune
        let alertsRune = advisor.evaluate(match: mNight, report: dummyHighReport)
        advisor.markRoshanKilled(at: 1000.0)
        let roshText = advisor.roshanStatus?.summaryText(currentClock: 1120.0) ?? ""
        let timingOK = alertsNight.contains(where: { $0.key == "night_5" }) &&
                       alertsNight.contains(where: { $0.key.hasPrefix("gold_") }) &&
                       alertsRune.contains(where: { $0.key == "rune_3" }) &&
                       roshText.contains("肉山")

        // Spectator / Replay GSI JSON parsing check (team2/team3 nested + selected_unit: true)
        let replayJSON = """
        {
          "map": {"clock_time": 612, "paused": false, "daytime": false},
          "player": {
            "team3": {
              "player7": {"gold": 2100, "gold_reliable": 680, "gold_unreliable": 1420}
            }
          },
          "hero": {
            "team2": {
              "player0": {"name": "npc_dota_hero_axe", "alive": true, "health_percent": 90, "selected_unit": false}
            },
            "team3": {
              "player7": {"name": "npc_dota_hero_morphling", "alive": true, "level": 12, "health_percent": 45, "mana_percent": 60, "xpos": 0, "ypos": 0, "selected_unit": true}
            }
          },
          "items": {
            "team3": {
              "player7": {
                "slot0": {"name": "item_black_king_bar", "cooldown": 0, "can_cast": true},
                "teleport0": {"name": "item_tpscroll", "cooldown": 0, "can_cast": true}
              }
            }
          }
        }
        """
        let gsiParser = GSIServer(port: 3001, onUpdate: { _ in })
        let parsedReplay = gsiParser.parseGSIJSON(Data(replayJSON.utf8))
        let replayGSIOK = (parsedReplay != nil) &&
                          parsedReplay!.isSpectatorMode &&
                          parsedReplay!.teamIsRadiant == false &&
                          parsedReplay!.localHeroName == "morphling" &&
                          parsedReplay!.spectatorEnemies.count == 1 &&
                          parsedReplay!.spectatorEnemies[0].heroID == "axe" &&
                          abs(parsedReplay!.localHPPercent - 0.45) < 0.01 &&
                          parsedReplay!.goldUnreliable == 1420 &&
                          parsedReplay!.hasBKBReady &&
                          parsedReplay!.hasTPReady

        // Issue #5 localization & untrackable (no template) check
        let locOK = HeroLocalization.displayNameZH("bristleback") == "刚背兽" &&
                    HeroLocalization.displayNameZH("nevermore") == "影魔" &&
                    HeroLocalization.displayNameZH("unknown_custom_hero") == "unknown_custom_hero"

        let noTplEngine = GankEngineWrapper()
        noTplEngine.registerEnemy(slot: 0, name: "pudge", threatWeight: 1.4) // no PNG template
        var noTplMatch = MatchState()
        noTplMatch.clockTime = 120.0
        let noTplReport = noTplEngine.evaluate(state: noTplMatch, aiCooldownSeconds: 12.0)
        let noTplOK = (noTplReport != nil) &&
                      noTplReport!.missingEnemyCount == 0 &&
                      noTplReport!.enemies.count == 1 &&
                      !noTplReport!.enemies[0].hasTemplate &&
                      noTplReport!.enemies[0].lastSeenZone == "No Template"

        return summary.totalEvents == 2 &&
               summary.truePositives == 1 &&
               summary.falseNegatives == 1 &&
               summary.falsePositives == 1 &&
               abs(summary.avgLeadTimeSec - 18.0) < 0.01 &&
               emptyEvents.isEmpty &&
               singleEvents.isEmpty &&
               drop5s.count == 1 &&
               drop6s.count == 1 &&
               drop10s.isEmpty &&
               geometryOK &&
               winGeometryOK &&
               topBarOK &&
               timingOK &&
               replayGSIOK &&
               locOK &&
               noTplOK
    }

    private static func makeTopBarStrip(deadSlots: Set<Int>) -> RGBAImage {
        let w = 100
        let h = 20
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for slot in 0..<5 {
            let isDead = deadSlots.contains(slot)
            let r: UInt8 = isDead ? 70 : 210
            let g: UInt8 = isDead ? 72 : 90
            let b: UInt8 = isDead ? 71 : 45
            for y in 0..<h {
                for x in (slot * 20)..<((slot + 1) * 20) {
                    let idx = (y * w + x) * 4
                    rgba[idx] = r
                    rgba[idx + 1] = g
                    rgba[idx + 2] = b
                    rgba[idx + 3] = 255
                }
            }
        }
        return RGBAImage(width: w, height: h, rgba: rgba)
    }

    private static func makeBackgroundMap(size: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 255, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let idx = (y * size + x) * 4
                // Dark terrain gradient (mimics Dota minimap fogged terrain)
                buf[idx] = UInt8(18 + (x * 12) / size)
                buf[idx + 1] = UInt8(24 + (y * 16) / size)
                buf[idx + 2] = UInt8(22 + ((x + y) * 10) / (2 * size))
                buf[idx + 3] = 255
            }
        }
        return buf
    }

    private static func makeSyntheticIcon(size: Int, r: UInt8, g: UInt8, b: UInt8, pattern: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: size * size * 4)
        let center = Double(size - 1) / 2.0
        let radius = Double(size) * 0.45

        for y in 0..<size {
            for x in 0..<size {
                let dx = Double(x) - center
                let dy = Double(y) - center
                if dx * dx + dy * dy > radius * radius { continue }
                let idx = (y * size + x) * 4
                let stripe: Bool
                switch pattern {
                case 0: stripe = (x + y) % 4 < 2
                case 1: stripe = (x % 4) < 2
                case 2: stripe = (y % 4) < 2
                default: stripe = abs(dx) < 2.2 || abs(dy) < 2.2
                }
                buf[idx] = stripe ? r : UInt8(min(255, Int(r) / 3 + 20))
                buf[idx + 1] = stripe ? g : UInt8(min(255, Int(g) / 3 + 20))
                buf[idx + 2] = stripe ? b : UInt8(min(255, Int(b) / 3 + 20))
                buf[idx + 3] = 255
            }
        }
        return buf
    }

    private static func blitIcon(into map: inout [UInt8], mapSize: Int, icon: [UInt8], iconSize: Int, cx: Int, cy: Int) {
        let ox = cx - iconSize / 2
        let oy = cy - iconSize / 2
        for y in 0..<iconSize {
            let my = oy + y
            if my < 0 || my >= mapSize { continue }
            for x in 0..<iconSize {
                let mx = ox + x
                if mx < 0 || mx >= mapSize { continue }
                let si = (y * iconSize + x) * 4
                if icon[si + 3] <= 128 { continue }
                let di = (my * mapSize + mx) * 4
                map[di] = icon[si]
                map[di + 1] = icon[si + 1]
                map[di + 2] = icon[si + 2]
                map[di + 3] = 255
            }
        }
    }
}
