import Foundation
import Network

/// Lightweight localhost HTTP server that receives Dota 2 Game State Integration (GSI) JSON POSTs.
final class GSIServer {
    private let port: UInt16
    private let queue = DispatchQueue(label: "dota.ganksense.gsi")
    private var listener: NWListener?
    private let onUpdate: (MatchState) -> Void
    private var lastState = MatchState()

    init(port: UInt16, defaultRadiant: Bool = true, onUpdate: @escaping (MatchState) -> Void) {
        self.port = port
        self.lastState.teamIsRadiant = defaultRadiant
        self.onUpdate = onUpdate
    }

    func start() throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "GSIServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(port)"])
        }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHTTPRequest(on: conn, buffer: Data())
    }

    private func receiveHTTPRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                conn.cancel()
                return
            }
            var acc = buffer
            if let chunk = data {
                acc.append(chunk)
            }
            // Reject oversized payloads (> 512 KB)
            if acc.count > 512 * 1024 {
                self.sendResponse(conn, status: "413 Payload Too Large", body: "too large")
                return
            }

            if let headerEnd = acc.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = acc[..<headerEnd.lowerBound]
                let bodyStart = headerEnd.upperBound
                let contentLength = self.parseContentLength(headerData: headerData)
                let bodyLength = acc.count - bodyStart

                if bodyLength >= contentLength {
                    let bodyData = acc[bodyStart..<(bodyStart + contentLength)]
                    if let updated = self.parseGSIJSON(Data(bodyData)) {
                        self.lastState = updated
                        self.onUpdate(updated)
                    }
                    self.sendResponse(conn, status: "200 OK", body: "ok")
                    return
                }
            }

            if isComplete || error != nil {
                conn.cancel()
            } else {
                self.receiveHTTPRequest(on: conn, buffer: acc)
            }
        }
    }

    private func parseContentLength(headerData: Data) -> Int {
        guard let headerStr = String(data: headerData, encoding: .utf8) else { return 0 }
        for line in headerStr.split(separator: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let value = lower.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                return max(0, Int(value) ?? 0)
            }
        }
        return 0
    }

    private func sendResponse(_ conn: NWConnection, status: String, body: String) {
        let resp = "HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    func parseGSIJSON(_ data: Data) -> MatchState? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        var state = lastState

        if let map = root["map"] as? [String: Any] {
            if let ct = numberAsDouble(map["clock_time"]) { state.clockTime = ct }
            if let p = map["paused"] as? Bool { state.paused = p }
            if let d = map["daytime"] as? Bool { state.daytime = d }
            if let ns = map["nightstalker_night"] as? Bool { state.nightstalkerNight = ns }
        }

        // Detect Spectator / Replay mode (nested `team2` / `team3` dictionaries) vs Live Player mode (flat dicts)
        if let heroRoot = root["hero"] as? [String: Any],
           (heroRoot["team2"] != nil || heroRoot["team3"] != nil) {
            state.isSpectatorMode = true
            if let (teamKey, playerKey, heroDict) = findSelectedSpectatorHero(heroRoot: heroRoot) {
                state.teamIsRadiant = (teamKey == "team2")
                applyHeroDict(heroDict, to: &state)

                // Extract real enemy roster from the opposite team dictionary
                let enemyTeamKey = (teamKey == "team2") ? "team3" : "team2"
                if let enemyTeamDict = heroRoot[enemyTeamKey] as? [String: Any] {
                    var parsedEnemies: [SpectatorEnemyInfo] = []
                    for ek in enemyTeamDict.keys.sorted() {
                        guard let eDict = enemyTeamDict[ek] as? [String: Any],
                              let rawName = eDict["name"] as? String, !rawName.isEmpty else { continue }
                        let heroID = HeroLocalization.canonicalID(rawName)
                        let alive = (eDict["alive"] as? Bool) ?? true
                        parsedEnemies.append(SpectatorEnemyInfo(heroID: heroID, alive: alive))
                    }
                    state.spectatorEnemies = Array(parsedEnemies.prefix(5))
                } else {
                    state.spectatorEnemies = []
                }

                if let playerRoot = root["player"] as? [String: Any],
                   let teamPlayers = playerRoot[teamKey] as? [String: Any],
                   let playerDict = teamPlayers[playerKey] as? [String: Any] {
                    applyPlayerDict(playerDict, to: &state)
                }

                if let itemsRoot = root["items"] as? [String: Any],
                   let teamItems = itemsRoot[teamKey] as? [String: Any],
                   let itemDict = teamItems[playerKey] as? [String: Any] {
                    applyItemsDict(itemDict, to: &state)
                }
            }
            return state
        }

        state.isSpectatorMode = false
        state.spectatorEnemies = []

        if let player = root["player"] as? [String: Any] {
            applyPlayerDict(player, to: &state)
        }

        if let hero = root["hero"] as? [String: Any] {
            applyHeroDict(hero, to: &state)
        }

        if let items = root["items"] as? [String: Any] {
            applyItemsDict(items, to: &state)
        }

        return state
    }

    private func findSelectedSpectatorHero(heroRoot: [String: Any]) -> (String, String, [String: Any])? {
        var fallback: (String, String, [String: Any])? = nil
        for teamKey in ["team2", "team3"] {
            guard let teamDict = heroRoot[teamKey] as? [String: Any] else { continue }
            for playerKey in teamDict.keys.sorted() {
                guard let heroDict = teamDict[playerKey] as? [String: Any] else { continue }
                if fallback == nil {
                    fallback = (teamKey, playerKey, heroDict)
                }
                if (heroDict["selected_unit"] as? Bool) == true {
                    return (teamKey, playerKey, heroDict)
                }
            }
        }
        return fallback
    }

    private func applyPlayerDict(_ player: [String: Any], to state: inout MatchState) {
        if let team = player["team_name"] as? String {
            state.teamIsRadiant = (team.lowercased() == "radiant")
        }
        if let g = numberAsDouble(player["gold"]) { state.goldTotal = Int32(max(0, g)) }
        if let gr = numberAsDouble(player["gold_reliable"]) { state.goldReliable = Int32(max(0, gr)) }
        if let gu = numberAsDouble(player["gold_unreliable"]) { state.goldUnreliable = Int32(max(0, gu)) }
    }

    private func applyHeroDict(_ hero: [String: Any], to state: inout MatchState) {
        if let name = hero["name"] as? String {
            state.localHeroName = name.replacingOccurrences(of: "npc_dota_hero_", with: "")
        }
        if let alive = hero["alive"] as? Bool { state.localHeroAlive = alive }
        if let hpPct = numberAsDouble(hero["health_percent"]) {
            state.localHPPercent = Float(min(max(hpPct / 100.0, 0.0), 1.0))
        }
        if let mpPct = numberAsDouble(hero["mana_percent"]) {
            state.localManaPercent = Float(min(max(mpPct / 100.0, 0.0), 1.0))
        }
        if let lvl = numberAsDouble(hero["level"]) { state.localLevel = Int32(lvl) }

        // Map Dota world coords roughly [-8200, 8200] to normalized [0, 1] (top-left origin)
        if let wx = numberAsDouble(hero["xpos"]), let wy = numberAsDouble(hero["ypos"]) {
            let nx = Float((wx + 8200.0) / 16400.0)
            let ny = Float(1.0 - (wy + 8200.0) / 16400.0)
            if nx >= 0, nx <= 1, ny >= 0, ny <= 1 {
                state.hasLocalPos = true
                state.localPosX = nx
                state.localPosY = ny
            }
        }
    }

    private func applyItemsDict(_ items: [String: Any], to state: inout MatchState) {
        var bkbReady = false
        var tpReady = false
        var escapeItemReady = false
        for (_, val) in items {
            guard let item = val as? [String: Any],
                  let name = item["name"] as? String else { continue }
            let cd = numberAsDouble(item["cooldown"]) ?? 0
            let canCast = (item["can_cast"] as? Bool) ?? (cd <= 0.1)
            if !canCast { continue }
            if name.contains("black_king_bar") { bkbReady = true }
            if name.contains("tpscroll") || name.contains("travel_boots") { tpReady = true }
            if name.contains("blink") || name.contains("force_staff") ||
               name.contains("invis_sword") || name.contains("silver_edge") ||
               name.contains("hurricane_pike") || name.contains("manta") {
                escapeItemReady = true
            }
        }
        state.hasBKBReady = bkbReady
        state.hasTPReady = tpReady
        state.hasEscapeReady = escapeItemReady
    }

    private func numberAsDouble(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let n = any as? NSNumber { return n.doubleValue }
        return nil
    }

    static func generateGSIConfig(port: UInt16) -> String {
        return """
        "DotaGankSense GSI"
        {
            "uri"           "http://127.0.0.1:\(port)/"
            "timeout"       "5.0"
            "buffer"        "0.1"
            "throttle"      "0.2"
            "heartbeat"     "15.0"
            "data"
            {
                "provider"      "1"
                "map"           "1"
                "player"        "1"
                "hero"          "1"
                "abilities"     "1"
                "items"         "1"
            }
        }
        """
    }
}
