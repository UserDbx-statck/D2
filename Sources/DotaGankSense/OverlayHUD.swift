import AppKit
import AVFoundation
import SwiftUI

enum OverlayGeometry {
    /// Converts a top-left normalized ROI [0, 1] into macOS Cocoa screen coordinates (bottom-left origin).
    static func cocoaRect(for roi: NormalizedRect, in screenFrame: CGRect) -> CGRect {
        let rx = max(0.0, min(roi.x, 0.98))
        let ry = max(0.0, min(roi.y, 0.98))
        let rw = max(0.02, min(roi.width, 1.0 - rx))
        let rh = max(0.02, min(roi.height, 1.0 - ry))

        let width = rw * screenFrame.width
        let height = rh * screenFrame.height
        let x = screenFrame.origin.x + rx * screenFrame.width
        let y = screenFrame.origin.y + screenFrame.height - (ry * screenFrame.height) - height
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Converts a normalized ROI inside a top-left-origin window frame (e.g. SCWindow.frame)
    /// into macOS Cocoa screen coordinates (bottom-left origin).
    static func cocoaRect(for roi: NormalizedRect, inWindowTopLeft windowFrame: CGRect, screenFrame: CGRect) -> CGRect {
        let rx = max(0.0, min(roi.x, 0.98))
        let ry = max(0.0, min(roi.y, 0.98))
        let rw = max(0.02, min(roi.width, 1.0 - rx))
        let rh = max(0.02, min(roi.height, 1.0 - ry))

        let width = rw * windowFrame.width
        let height = rh * windowFrame.height
        let topLeftX = windowFrame.origin.x + rx * windowFrame.width
        let topLeftY = windowFrame.origin.y + ry * windowFrame.height
        let cocoaY = screenFrame.origin.y + screenFrame.height - topLeftY - height
        return CGRect(x: topLeftX, y: cocoaY, width: width, height: height)
    }

    static func shortHeroTag(_ name: String) -> String {
        let parts = name.split(separator: " ")
        if parts.count >= 2 {
            return parts.prefix(2).compactMap { $0.first }.map(String.init).joined().uppercased()
        }
        return String(name.prefix(4)).uppercased()
    }
}

final class HeroIconCache {
    static let shared = HeroIconCache()
    private var cache: [String: NSImage] = [:]
    private let lock = NSLock()
    var baseDirectory: String = "Assets/heroes"

    func image(for heroName: String) -> NSImage? {
        let key = HeroLocalization.canonicalID(heroName)
        lock.lock()
        if let hit = cache[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        let path = URL(fileURLWithPath: baseDirectory).appendingPathComponent("\(key).png").path
        guard let img = NSImage(contentsOfFile: path) else { return nil }

        lock.lock()
        cache[key] = img
        lock.unlock()
        return img
    }
}

final class HUDStateModel: ObservableObject {
    @Published var report: RiskReport?
    @Published var advice: CodexAdvice?
    @Published var statusLine: String = "等待 GSI 与小地图信号..."
    @Published var isAnalyzingAI: Bool = false
    @Published var showMiniRadar: Bool = true
    @Published var localHeroNameZH: String = "未知英雄"
    @Published var rosterHint: String? = nil
    @Published var unreliableGold: Int32 = 0
    @Published var nextObjectiveText: String = "等待出兵号角"
    @Published var roshanText: String? = nil
    @Published var latestTimingAlert: String? = nil
    var onMarkRoshanKilled: (() -> Void)? = nil
    var onClearRoshan: (() -> Void)? = nil
}

/// Shared minimap canvas used both for the direct transparent overlay over the in-game minimap
/// and for the compact tactical mini-radar inside the corner HUD.
struct MinimapTacticalCanvas: View {
    let report: RiskReport?
    let drawBackgroundGrid: Bool

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height

            ZStack(alignment: .topLeading) {
                if drawBackgroundGrid {
                    // Dark tactical grid + mid/river reference diagonals
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.black.opacity(0.65))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.white.opacity(0.2), lineWidth: 1)
                        )
                    Path { path in
                        // Mid lane diagonal (bottom-left to top-right)
                        path.move(to: CGPoint(x: 0, y: h))
                        path.addLine(to: CGPoint(x: w, y: 0))
                        // River diagonal (top-left to bottom-right)
                        path.move(to: CGPoint(x: 0, y: 0))
                        path.addLine(to: CGPoint(x: w, y: h))
                    }
                    .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                } else {
                    // Subtle corner alignment ticks so the user can verify minimapROI calibration
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(Color.cyan.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [6, 6]))
                }

                if let r = report {
                    // Local hero dot (only needed on embedded mini-radar; game minimap already shows self)
                    if drawBackgroundGrid {
                        let lx = CGFloat(r.localPosX) * w
                        let ly = CGFloat(r.localPosY) * h
                        Circle()
                            .fill(Color.green)
                            .frame(width: 8, height: 8)
                            .overlay(Circle().stroke(Color.white, lineWidth: 1))
                            .position(x: lx, y: ly)
                    }

                    ForEach(r.enemies) { e in
                        if e.everSeen && !e.isDead {
                            let ex = CGFloat(e.lastSeenX) * w
                            let ey = CGFloat(e.lastSeenY) * h

                            if e.visibleNow {
                                if drawBackgroundGrid {
                                    Circle()
                                        .fill(Color.red)
                                        .frame(width: 7, height: 7)
                                        .position(x: ex, y: ey)
                                }
                            } else {
                                // Missing hero: semi-transparent grayscale hero avatar with centered missing seconds
                                let markerColor: Color = e.individualRisk >= 24 ? .red : (e.missingSeconds >= 8 ? .orange : .yellow)
                                let iconDim: CGFloat = drawBackgroundGrid ? 20 : 26

                                // Subtle direction vector arrow before entering fog
                                let speed = hypot(e.velocityX, e.velocityY)
                                if speed > 0.005 {
                                    let scale = min(CGFloat(20.0), max(CGFloat(10.0), CGFloat(speed) * 240.0))
                                    let dx = CGFloat(e.velocityX / speed) * scale
                                    let dy = CGFloat(e.velocityY / speed) * scale
                                    Path { p in
                                        p.move(to: CGPoint(x: ex, y: ey))
                                        p.addLine(to: CGPoint(x: ex + dx, y: ey + dy))
                                    }
                                    .stroke(markerColor.opacity(0.8), lineWidth: 1.6)
                                }

                                ZStack {
                                    if let nsImg = HeroIconCache.shared.image(for: e.heroName) {
                                        Image(nsImage: nsImg)
                                            .resizable()
                                            .interpolation(.high)
                                            .aspectRatio(contentMode: .fit)
                                            .frame(width: iconDim, height: iconDim)
                                            .saturation(0.0)
                                            .opacity(0.76)
                                            .clipShape(Circle())
                                            .overlay(
                                                Circle()
                                                    .stroke(markerColor.opacity(0.85), lineWidth: 1.5)
                                            )
                                    } else {
                                        Circle()
                                            .fill(Color.black.opacity(0.72))
                                            .frame(width: iconDim, height: iconDim)
                                            .overlay(
                                                Circle().stroke(markerColor.opacity(0.85), lineWidth: 1.5)
                                            )
                                    }

                                    Text("\(Int(e.missingSeconds))s")
                                        .font(.system(size: drawBackgroundGrid ? 8.5 : 10, weight: .heavy, design: .monospaced))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 2)
                                        .background(Color.black.opacity(0.55))
                                        .cornerRadius(3)
                                        .shadow(color: .black, radius: 1.5, x: 0, y: 0)
                                }
                                .position(x: min(max(ex, iconDim * 0.55), w - iconDim * 0.55),
                                          y: min(max(ey, iconDim * 0.55), h - iconDim * 0.55))
                            }
                        }
                    }
                }
            }
        }
    }
}

struct MinimapGhostOverlayView: View {
    @ObservedObject var model: HUDStateModel

    var body: some View {
        MinimapTacticalCanvas(report: model.report, drawBackgroundGrid: false)
            .background(Color.clear)
    }
}

struct HUDView: View {
    @ObservedObject var model: HUDStateModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("DotaGankSense")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                Spacer()
                if let r = model.report {
                    Text(r.riskLevel.labelZH)
                        .font(.system(size: 12, weight: .bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(color(for: r.riskLevel).opacity(0.85))
                        .foregroundColor(.white)
                        .cornerRadius(4)
                }
            }

            if let r = model.report {
                HStack(spacing: 12) {
                    metricBlock(title: "Gank 风险", value: "\(Int(r.gankRiskScore))%", color: color(for: r.riskLevel))
                    metricBlock(title: "收线风险", value: "\(Int(r.farmRiskScore))%", color: r.farmRiskScore >= 60 ? .orange : .green)
                    metricBlock(title: "消失敌方", value: "\(r.missingEnemyCount)/\(r.trackedEnemyCount)", color: r.missingEnemyCount >= 3 ? .red : .yellow)
                }

                Text("己方: \(model.localHeroNameZH) | \(r.localZone) | 不可靠钱: \(model.unreliableGold)")
                    .font(.system(size: 11))
                    .foregroundColor(model.unreliableGold >= 1000 ? .yellow : .white.opacity(0.85))
                    .lineLimit(1)

                if let hint = model.rosterHint {
                    Text(hint)
                        .font(.system(size: 10))
                        .foregroundColor(.green.opacity(0.85))
                }

                HStack(spacing: 6) {
                    Text("下个节点: \(model.nextObjectiveText)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(.cyan)
                        .lineLimit(1)
                    Spacer()
                    if let markRoshan = model.onMarkRoshanKilled {
                        Button("记肉山") {
                            markRoshan()
                        }
                        .font(.system(size: 10, weight: .semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                if let roshText = model.roshanText {
                    HStack {
                        Text("Roshan: \(roshText)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(.orange)
                        Spacer()
                        if let clearRosh = model.onClearRoshan {
                            Button("清除") { clearRosh() }
                                .font(.system(size: 9))
                                .buttonStyle(.plain)
                                .foregroundColor(.white.opacity(0.6))
                        }
                    }
                }

                if let timingMsg = model.latestTimingAlert {
                    Text("节奏提醒: \(timingMsg)")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(.mint)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if model.showMiniRadar {
                    HStack {
                        Spacer()
                        MinimapTacticalCanvas(report: r, drawBackgroundGrid: true)
                            .frame(width: 156, height: 156)
                        Spacer()
                    }
                }

                Divider().background(Color.white.opacity(0.2))

                ForEach(r.enemies) { e in
                    let untrackable = (!e.hasTemplate && !e.everSeen && !e.isDead)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(e.isDead ? Color.gray : (untrackable ? Color.gray.opacity(0.6) : (e.visibleNow ? Color.green : (e.missingSeconds >= 8 ? Color.red : Color.yellow))))
                            .frame(width: 7, height: 7)
                        Text(HeroLocalization.displayNameZH(e.heroName))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor((e.isDead || untrackable) ? .white.opacity(0.55) : .white)
                            .lineLimit(1)
                            .frame(width: 84, alignment: .leading)
                        Text(e.isDead ? "阵亡" : (untrackable ? "缺模板" : (e.visibleNow ? "可见" : (e.everSeen ? "消失 \(Int(e.missingSeconds))s" : "未露头"))))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(e.isDead ? .gray : (untrackable ? .yellow.opacity(0.75) : (e.visibleNow ? .green : .orange)))
                            .frame(width: 66, alignment: .leading)
                        Text(untrackable ? "需头像PNG" : e.lastSeenZone)
                            .font(.system(size: 10))
                            .foregroundColor((e.isDead || untrackable) ? .gray : .white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
            } else {
                Text(model.statusLine)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.75))
            }

            if model.isAnalyzingAI {
                Text("Codex 分析局势中...")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.cyan)
            } else if let advice = model.advice {
                Divider().background(Color.white.opacity(0.2))
                Text("Codex [\(advice.verdict) \(advice.gankProbability)%]: \(advice.calloutZH)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.yellow)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 340)
        .background(Color.black.opacity(0.72))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
    }

    private func metricBlock(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.65))
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundColor(color)
        }
    }

    private func color(for level: RiskLevel) -> Color {
        switch level {
        case .low: return .green
        case .medium: return .yellow
        case .high: return .orange
        case .critical: return .red
        }
    }
}

final class OverlayWindowController {
    private var hudWindow: NSWindow?
    private var minimapPanel: NSPanel?
    let model = HUDStateModel()

    func show(
        showHUD: Bool,
        hudWindowMode: String,
        hudAlwaysOnTop: Bool,
        showMiniRadarInHUD: Bool,
        showMinimapGhostOverlay: Bool,
        minimapROI: NormalizedRect
    ) {
        DispatchQueue.main.async {
            self.model.showMiniRadar = showMiniRadarInHUD

            let screen = NSScreen.main
            let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let fullFrame = screen?.frame ?? visibleFrame

            if showHUD && self.hudWindow == nil {
                let width: CGFloat = 356
                let height: CGFloat = showMiniRadarInHUD ? 490 : 320
                let rect = NSRect(
                    x: visibleFrame.maxX - width - 16,
                    y: visibleFrame.maxY - height - 20,
                    width: width,
                    height: height
                )

                if hudWindowMode.lowercased() == "overlay" {
                    let panel = Self.makeTransparentPanel(rect: rect)
                    panel.contentView = NSHostingView(rootView: HUDView(model: self.model))
                    panel.orderFrontRegardless()
                    self.hudWindow = panel
                } else {
                    let win = NSWindow(
                        contentRect: rect,
                        styleMask: [.titled, .closable, .miniaturizable],
                        backing: .buffered,
                        defer: false
                    )
                    win.title = "DotaGankSense 局势面板"
                    win.isReleasedWhenClosed = false
                    win.isMovableByWindowBackground = true
                    win.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.96)
                    win.level = hudAlwaysOnTop ? .floating : .normal
                    win.contentView = NSHostingView(rootView: HUDView(model: self.model))
                    win.makeKeyAndOrderFront(nil)
                    self.hudWindow = win
                }
            }

            if showMinimapGhostOverlay && self.minimapPanel == nil {
                let rect = OverlayGeometry.cocoaRect(for: minimapROI, in: fullFrame)
                let panel = Self.makeTransparentPanel(rect: rect)
                panel.contentView = NSHostingView(rootView: MinimapGhostOverlayView(model: self.model))
                panel.orderFrontRegardless()
                self.minimapPanel = panel
            }
        }
    }

    func close() {
        DispatchQueue.main.async {
            self.hudWindow?.close()
            self.hudWindow = nil
            self.minimapPanel?.close()
            self.minimapPanel = nil
        }
    }

    func updateMinimapBounds(windowFrameTopLeft: CGRect, roi: NormalizedRect) {
        DispatchQueue.main.async {
            guard let panel = self.minimapPanel else { return }
            let fullFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let newRect = OverlayGeometry.cocoaRect(for: roi, inWindowTopLeft: windowFrameTopLeft, screenFrame: fullFrame)
            panel.setFrame(newRect, display: true)
        }
    }

    private static func makeTransparentPanel(rect: NSRect) -> NSPanel {
        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        return panel
    }
}

final class VoiceNotifier {
    private let synthesizer = AVSpeechSynthesizer()
    private var lastSpokenAt: Date = .distantPast
    private let minInterval: TimeInterval = 8.0

    func speak(_ text: String) {
        let now = Date()
        guard now.timeIntervalSince(lastSpokenAt) >= minInterval else { return }
        lastSpokenAt = now

        DispatchQueue.main.async {
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
            utterance.rate = 0.53
            self.synthesizer.speak(utterance)
        }
    }
}
