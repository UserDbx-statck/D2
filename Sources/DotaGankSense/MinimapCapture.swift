import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

struct RGBAImage {
    let width: Int
    let height: Int
    let rgba: [UInt8]
}

enum TemplateLoader {
    /// Loads a PNG/JPEG hero minimap icon into tightly packed RGBA8888 bytes.
    /// If `targetSize` > 0, resizes the icon cleanly to `targetSize x targetSize` (e.g. 20x20 for a 256x256 minimap).
    static func loadRGBA(fromPath path: String, targetSize: Int = 0) -> RGBAImage? {
        let url = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW >= 4, srcH >= 4, srcW <= 256, srcH <= 256 else { return nil }

        let w = (targetSize >= 8 && targetSize <= 64) ? targetSize : srcW
        let h = (targetSize >= 8 && targetSize <= 64) ? targetSize : srcH

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return RGBAImage(width: w, height: h, rgba: rgba)
    }

    static func writePNG(image: RGBAImage, toPath path: String) -> Bool {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let provider = CGDataProvider(data: Data(image.rgba) as CFData),
              let cgImage = CGImage(
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: image.width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            return false
        }
        let url = URL(fileURLWithPath: path)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        return CGImageDestinationFinalize(dest)
    }
}

/// Captures the configured minimap ROI on macOS using ScreenCaptureKit.
/// Supports locking directly onto the Dota 2 window (macOS Windowed mode) or falling back to full display.
final class MinimapCapture: NSObject, SCStreamOutput {
    private let roi: NormalizedRect
    private let fps: Double
    private let captureTargetWindow: Bool
    private let targetWindowName: String
    private let onTargetBounds: ((CGRect, String) -> Void)?
    private let onFrame: (RGBAImage) -> Void
    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "dota.ganksense.capture")

    init(
        roi: NormalizedRect,
        fps: Double,
        captureTargetWindow: Bool = true,
        targetWindowName: String = "dota",
        onTargetBounds: ((CGRect, String) -> Void)? = nil,
        onFrame: @escaping (RGBAImage) -> Void
    ) {
        self.roi = roi
        self.fps = max(1.0, min(fps, 15.0))
        self.captureTargetWindow = captureTargetWindow
        self.targetWindowName = targetWindowName.lowercased()
        self.onTargetBounds = onTargetBounds
        self.onFrame = onFrame
        super.init()
    }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "MinimapCapture", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display available"])
        }

        let filter: SCContentFilter
        let sourceWidth: Double
        let sourceHeight: Double

        if captureTargetWindow, let targetWin = findTargetWindow(in: content.windows) {
            filter = SCContentFilter(desktopIndependentWindow: targetWin)
            sourceWidth = Double(targetWin.frame.width)
            sourceHeight = Double(targetWin.frame.height)
            let label = targetWin.owningApplication?.applicationName ?? targetWin.title ?? "Dota 2 Window"
            onTargetBounds?(targetWin.frame, "window:\(label)")
        } else {
            filter = SCContentFilter(display: display, excludingWindows: [])
            sourceWidth = Double(display.width)
            sourceHeight = Double(display.height)
            onTargetBounds?(CGRect(x: 0, y: 0, width: sourceWidth, height: sourceHeight), "display:main")
        }

        let config = SCStreamConfiguration()
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.queueDepth = 1
        config.showsCursor = false

        let cropX = max(0.0, min(roi.x, 0.95)) * sourceWidth
        let cropY = max(0.0, min(roi.y, 0.95)) * sourceHeight
        let cropW = max(32.0, min(roi.width * sourceWidth, sourceWidth - cropX))
        let cropH = max(32.0, min(roi.height * sourceHeight, sourceHeight - cropY))

        config.sourceRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
        // Normalize output size to <= 160x160 to minimize WindowServer GPU readback & CPU matching cost.
        let targetW = min(160, Int(cropW))
        let targetH = min(160, Int(cropH))
        config.width = max(32, targetW)
        config.height = max(32, targetH)

        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try await stream.startCapture()
        self.stream = stream
    }

    private func findTargetWindow(in windows: [SCWindow]) -> SCWindow? {
        guard !targetWindowName.isEmpty else { return nil }
        return windows
            .filter { w in
                guard w.frame.width >= 300, w.frame.height >= 200 else { return false }
                let appName = (w.owningApplication?.applicationName ?? "").lowercased()
                let bundleID = (w.owningApplication?.bundleIdentifier ?? "").lowercased()
                let title = (w.title ?? "").lowercased()
                return appName.contains(targetWindowName) ||
                       bundleID.contains(targetWindowName) ||
                       title.contains(targetWindowName)
            }
            .max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })
    }

    func stop() async {
        if let stream = stream {
            try? await stream.stopCapture()
        }
        stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer),
              width >= 16, height >= 16 else {
            return
        }

        let src = baseAddr.assumingMemoryBound(to: UInt8.self)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)

        // Convert BGRA -> tightly packed RGBA
        for y in 0..<height {
            let srcRow = src.advanced(by: y * bytesPerRow)
            let dstRowOffset = y * width * 4
            for x in 0..<width {
                let s = x * 4
                let d = dstRowOffset + x * 4
                rgba[d] = srcRow[s + 2]     // R
                rgba[d + 1] = srcRow[s + 1] // G
                rgba[d + 2] = srcRow[s]     // B
                rgba[d + 3] = srcRow[s + 3] // A
            }
        }

        onFrame(RGBAImage(width: width, height: height, rgba: rgba))
    }
}
