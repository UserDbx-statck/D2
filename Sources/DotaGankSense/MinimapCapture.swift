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
    static func loadRGBA(fromPath path: String) -> RGBAImage? {
        let url = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let w = cgImage.width
        let h = cgImage.height
        guard w >= 4, h >= 4, w <= 128, h <= 128 else { return nil }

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
final class MinimapCapture: NSObject, SCStreamOutput {
    private let roi: NormalizedRect
    private let fps: Double
    private let onFrame: (RGBAImage) -> Void
    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "dota.ganksense.capture")

    init(roi: NormalizedRect, fps: Double, onFrame: @escaping (RGBAImage) -> Void) {
        self.roi = roi
        self.fps = max(1.0, min(fps, 15.0))
        self.onFrame = onFrame
        super.init()
    }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "MinimapCapture", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display available"])
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.queueDepth = 2

        let displayW = Double(display.width)
        let displayH = Double(display.height)
        let cropX = max(0.0, min(roi.x, 0.95)) * displayW
        let cropY = max(0.0, min(roi.y, 0.95)) * displayH
        let cropW = max(32.0, min(roi.width * displayW, displayW - cropX))
        let cropH = max(32.0, min(roi.height * displayH, displayH - cropY))

        config.sourceRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
        // Normalize output size to <= 256x256 for fast C++ template matching.
        let targetW = min(256, Int(cropW))
        let targetH = min(256, Int(cropH))
        config.width = max(32, targetW)
        config.height = max(32, targetH)

        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try await stream.startCapture()
        self.stream = stream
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
