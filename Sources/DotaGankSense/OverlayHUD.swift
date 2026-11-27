import AppKit
import AVFoundation
import SwiftUI

final class HUDStateModel: ObservableObject {
    @Published var report: RiskReport?
    @Published var advice: CodexAdvice?
    @Published var statusLine: String = "等待 GSI 与小地图信号..."
    @Published var isAnalyzingAI: Bool = false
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

                Text("当前位置: \(r.localZone)")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.8))

                Divider().background(Color.white.opacity(0.2))

                ForEach(r.enemies) { e in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(e.visibleNow ? Color.green : (e.missingSeconds >= 8 ? Color.red : Color.yellow))
                            .frame(width: 7, height: 7)
                        Text(e.heroName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .frame(width: 96, alignment: .leading)
                        Text(e.visibleNow ? "可见" : (e.everSeen ? "消失 \(Int(e.missingSeconds))s" : "未露头"))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(e.visibleNow ? .green : .orange)
                            .frame(width: 66, alignment: .leading)
                        Text(e.lastSeenZone)
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.75))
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
    private var panel: NSPanel?
    let model = HUDStateModel()

    func show() {
        DispatchQueue.main.async {
            if self.panel != nil { return }
            let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let width: CGFloat = 350
            let height: CGFloat = 290
            let rect = NSRect(
                x: screenFrame.maxX - width - 20,
                y: screenFrame.maxY - height - 20,
                width: width,
                height: height
            )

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
            panel.contentView = NSHostingView(rootView: HUDView(model: self.model))
            panel.orderFrontRegardless()
            self.panel = panel
        }
    }

    func close() {
        DispatchQueue.main.async {
            self.panel?.close()
            self.panel = nil
        }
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
