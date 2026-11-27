import Foundation

struct TopBarSlotChange {
    let slot: Int
    let isDead: Bool
    let meanSaturation: Float
}

/// Detects dead/respawning enemy heroes from the 5-portrait horizontal strip at the top HUD bar.
/// Dead Dota 2 portraits turn grayscale (very low HSV saturation). Uses 2-frame debounce to prevent flicker.
final class TopBarDetector {
    private let saturationThreshold: Float
    private var confirmedDead: [Bool] = Array(repeating: false, count: 5)
    private var pendingDeadStreak: [Int] = Array(repeating: 0, count: 5)
    private var pendingAliveStreak: [Int] = Array(repeating: 0, count: 5)

    init(saturationThreshold: Float = 0.11) {
        self.saturationThreshold = max(0.03, min(saturationThreshold, 0.35))
    }

    func reset() {
        confirmedDead = Array(repeating: false, count: 5)
        pendingDeadStreak = Array(repeating: 0, count: 5)
        pendingAliveStreak = Array(repeating: 0, count: 5)
    }

    /// Evaluates a 5-portrait RGBA strip and returns only slots whose confirmed alive/dead state changed.
    func analyzeStrip(_ image: RGBAImage) -> [TopBarSlotChange] {
        guard image.width >= 25, image.height >= 8,
              image.rgba.count >= image.width * image.height * 4 else {
            return []
        }

        let slotWidth = image.width / 5
        var changes: [TopBarSlotChange] = []

        for slot in 0..<5 {
            let x0 = slot * slotWidth + slotWidth / 5
            let x1 = min(image.width, (slot + 1) * slotWidth - slotWidth / 5)
            let y0 = image.height / 5
            let y1 = max(y0 + 1, image.height - image.height / 5)

            let sat = meanSaturation(rgba: image.rgba, width: image.width, x0: x0, x1: x1, y0: y0, y1: y1)
            let looksDead = (sat < saturationThreshold)

            if looksDead {
                pendingDeadStreak[slot] += 1
                pendingAliveStreak[slot] = 0
                if !confirmedDead[slot] && pendingDeadStreak[slot] >= 2 {
                    confirmedDead[slot] = true
                    changes.append(TopBarSlotChange(slot: slot, isDead: true, meanSaturation: sat))
                }
            } else {
                pendingAliveStreak[slot] += 1
                pendingDeadStreak[slot] = 0
                if confirmedDead[slot] && pendingAliveStreak[slot] >= 2 {
                    confirmedDead[slot] = false
                    changes.append(TopBarSlotChange(slot: slot, isDead: false, meanSaturation: sat))
                }
            }
        }
        return changes
    }

    func isSlotDead(_ slot: Int) -> Bool {
        guard slot >= 0, slot < 5 else { return false }
        return confirmedDead[slot]
    }

    private func meanSaturation(rgba: [UInt8], width: Int, x0: Int, x1: Int, y0: Int, y1: Int) -> Float {
        var sumSat: Float = 0.0
        var count: Int = 0

        for y in y0..<y1 {
            let row = y * width * 4
            for x in x0..<x1 {
                let idx = row + x * 4
                let r = Float(rgba[idx])
                let g = Float(rgba[idx + 1])
                let b = Float(rgba[idx + 2])
                let maxC = max(r, max(g, b))
                let minC = min(r, min(g, b))
                let sat = maxC > 1.0 ? ((maxC - minC) / maxC) : 0.0
                sumSat += sat
                count += 1
            }
        }
        return count > 0 ? (sumSat / Float(count)) : 0.0
    }
}
