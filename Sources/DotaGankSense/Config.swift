import Foundation

struct NormalizedRect: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    /// Uncalibrated default for standard 16:9 bottom-left Dota 2 minimap.
    /// Must be calibrated to the user's exact resolution and HUD minimap side before live play.
    static let uncalibratedDefaultBottomLeft = NormalizedRect(
        x: 0.0,
        y: 0.74,
        width: 0.145,
        height: 0.26
    )

    /// Uncalibrated defaults for the 5 enemy hero portraits in the top HUD bar (16:9).
    static let uncalibratedDefaultDireTopBar = NormalizedRect(
        x: 0.545,
        y: 0.004,
        width: 0.165,
        height: 0.042
    )
    static let uncalibratedDefaultRadiantTopBar = NormalizedRect(
        x: 0.290,
        y: 0.004,
        width: 0.165,
        height: 0.042
    )
}

struct EnemyHeroConfig: Codable, Equatable {
    var name: String
    var threatWeight: Float
    /// Optional PNG file path relative to `heroTemplateDir` or absolute path.
    var templateFile: String?
}

struct AppConfig: Codable {
    var gsiPort: UInt16 = 3001
    var teamIsRadiant: Bool = true
    var captureFPS: Double = 2.0
    var matchThreshold: Float = 0.74
    /// Target square pixel size when resizing loaded hero icon PNGs for the 160x160 minimap frame.
    /// C++ tracker automatically searches 0.78x / 1.0x / 1.30x around this size (default 16 -> covers ~12px, 16px, 21px).
    var templateIconSize: Int = 16
    /// When true, ScreenCaptureKit locks onto the Dota 2 application window (ideal for macOS Windowed mode)
    /// and applies `minimapROI` relative to the game window frame; falls back to main display if not found.
    var captureTargetWindow: Bool = true
    var targetWindowName: String = "dota"
    /// Uncalibrated until user calibrates on their display/window + Dota 2 HUD settings.
    var minimapROI: NormalizedRect = .uncalibratedDefaultBottomLeft
    var heroTemplateDir: String = "Assets/heroes"
    var localHeroTemplateFile: String? = nil

    /// Local Codex CLI settings. Leave `codexExecutable` nil for auto-discovery.
    var codexEnabled: Bool = true
    var codexExecutable: String? = nil
    var codexModel: String? = nil
    var codexAttachMinimapImage: Bool = false
    var codexCooldownSeconds: Double = 14.0
    var codexTimeoutSeconds: Double = 18.0

    var voiceAlertsEnabled: Bool = true
    var overlayEnabled: Bool = true
    /// "standalone": normal draggable window placed beside the Dota 2 window (recommended for Windowed mode).
    /// "overlay": transparent click-through floating panel over the top-right corner of the screen.
    var hudWindowMode: String = "standalone"
    /// Keep standalone HUD window above other windows (false = normal side-by-side window).
    var hudAlwaysOnTop: Bool = false
    /// Direct transparent click-through overlay aligned to `minimapROI` (shows missing hero ghosts, timers, arrows, reach rings).
    var minimapOverlayEnabled: Bool = true
    /// Compact 156x156 tactical mini-radar embedded inside the HUD window.
    var hudMiniRadarEnabled: Bool = true

    /// Top-bar enemy portrait grayscale dead/respawn detector (disabled by default to keep only 1 SCStream for max game FPS).
    var topBarDeadDetectionEnabled: Bool = false
    /// Optional explicit ROI for enemy 5-portrait top bar; nil auto-picks Radiant/Dire side default.
    var enemyTopBarROI: NormalizedRect? = nil
    var deadPortraitSaturationThreshold: Float = 0.11

    /// Mid-lane rhythm reminders (runes, nightfall, wisdom, tormentor) and unreliable gold guard.
    var rhythmRemindersEnabled: Bool = true
    var unreliableGoldWarnThreshold: Int32 = 1000

    /// Telemetry JSONL recording for replay backtesting & precision/recall tuning.
    var recordTelemetry: Bool = true
    var telemetryLogDir: String = "Logs"

    /// Enemy lineup to track (fill per match or via config file).
    var enemies: [EnemyHeroConfig] = [
        EnemyHeroConfig(name: "Spirit Breaker", threatWeight: 1.5, templateFile: "spirit_breaker.png"),
        EnemyHeroConfig(name: "Shadow Fiend", threatWeight: 1.1, templateFile: "shadow_fiend.png"),
        EnemyHeroConfig(name: "Earthshaker", threatWeight: 1.35, templateFile: "earthshaker.png"),
        EnemyHeroConfig(name: "Bounty Hunter", threatWeight: 1.45, templateFile: "bounty_hunter.png"),
        EnemyHeroConfig(name: "Faceless Void", threatWeight: 1.0, templateFile: "faceless_void.png")
    ]

    static func load(from path: String) throws -> AppConfig {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try JSONDecoder().decode(AppConfig.self, from: data)
    }

    func save(to path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    /// Auto-discovers locally installed `codex` CLI (explicit config, PATH, Homebrew, nvm).
    func resolveCodexExecutable() -> String? {
        let fm = FileManager.default
        if let explicit = codexExecutable, !explicit.isEmpty, fm.isExecutableFile(atPath: explicit) {
            return explicit
        }

        var candidates: [String] = []
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append(String(dir) + "/codex")
            }
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            NSHomeDirectory() + "/.local/bin/codex",
            NSHomeDirectory() + "/.npm-global/bin/codex"
        ])

        // Scan nvm installations (newest version first)
        let nvmRoot = NSHomeDirectory() + "/.nvm/versions/node"
        if let versions = try? fm.contentsOfDirectory(atPath: nvmRoot) {
            for ver in versions.sorted().reversed() {
                candidates.append("\(nvmRoot)/\(ver)/bin/codex")
            }
        }

        for candidate in candidates {
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}
