import AppKit
import IineCore
import ScreenCaptureKit
import CoreMedia
import CoreVideo

protocol ScrollFrameCapturing: Sendable {
    func capture(globalRect: CGRect) async -> CGImage?
    func startStream(globalRect: CGRect) async -> ScrollFrameStream?
}

extension ScrollFrameCapturing {
    func startStream(globalRect: CGRect) async -> ScrollFrameStream? { nil }
}

/// finish 会关闭输入，已排队的画面仍可按顺序读完。
struct ScrollFrameStream: Sendable {
    let frames: AsyncStream<CGImage>
    let finish: @Sendable () -> Void
}

@available(macOS 12.3, *)
private final class ScreenFrameOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let sink: AsyncStream<CGImage>.Continuation

    init(sink: AsyncStream<CGImage>.Continuation) { self.sink = sink }

    func stream(_ stream: SCStream, didStopWithError error: Error) { sink.finish() }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let buffer = sampleBuffer.imageBuffer,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        // 拼接器会保留参考帧，复制像素让系统立即收回有限的 IOSurface。
        guard let address = CVPixelBufferGetBaseAddress(buffer),
              let provider = CGDataProvider(data: Data(bytes: address, count: stride * height) as CFData),
              let image = CGImage(width: CVPixelBufferGetWidth(buffer), height: height,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                space: CVImageBufferGetColorSpace(buffer)?.takeUnretainedValue() ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        sink.yield(image)
    }
}

/// 抓取指定屏幕上的矩形区域。
///
/// 整个类型是 actor：ScreenCaptureKit 的捕获请求与 Vision 一样必须离开主线程，
/// 放在主 actor 上 await 会让主线程参与 XPC 往返，滚动时整机失去响应。
/// 优先 ScreenCaptureKit 并排除本进程窗口；连续失败后永久退回确定性抓取，
/// 避免每帧都去撞同一个错误。
actor ScreenScrollFrameCapturer: ScrollFrameCapturing {
    private let displayID: CGDirectDisplayID
    private let scale: CGFloat
    private let excludedWindowNumber: Int
    // SCShareableContent 是 macOS 12.3+ 类型，而包的最低部署目标是 12.0；
    // 存储属性无法用 #available 保护，因此缓存按 AnyObject 存放，仅在可用性分支内强转。
    private var cachedContent: AnyObject?
    private var screenCaptureKitFailures = 0
    private static let maximumScreenCaptureKitFailures = 2

    init(displayID: CGDirectDisplayID, scale: CGFloat, excludedWindowNumber: Int) {
        self.displayID = displayID
        self.scale = scale
        self.excludedWindowNumber = excludedWindowNumber
    }

    func capture(globalRect: CGRect) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let bounds = CGDisplayBounds(displayID)
        guard !bounds.isEmpty, bounds.intersects(globalRect) else { return nil }
        let rect = Self.alignedCaptureRect(globalRect, bounds: bounds, scale: scale)
        if #available(macOS 14.0, *),
           screenCaptureKitFailures < Self.maximumScreenCaptureKitFailures {
            if let image = await ScreenCaptureKitGate.shared.capture({
                await self.captureWithScreenCaptureKit(rect)
            }) {
                screenCaptureKitFailures = 0
                return image
            }
            screenCaptureKitFailures += 1
        }
        guard !Task.isCancelled else { return nil }
        return captureBelowOwnWindow(rect)
    }

    /// 首帧由 ImageOutput.crop 向外取整到像素边界。后续帧若只对宽高四舍五入，配准就会因尺寸差 1px 而失败。
    static func alignedCaptureRect(_ rect: CGRect, bounds: CGRect, scale: CGFloat) -> CGRect {
        let local = RectMath.toViewRect(globalRect: rect, displayBounds: bounds, viewHeight: bounds.height)
        let pixels = RectMath.imageRect(fromViewRect: local, viewHeight: bounds.height, scale: scale).integral
        return CGRect(x: bounds.minX + pixels.minX / scale, y: bounds.minY + pixels.minY / scale,
                      width: pixels.width / scale, height: pixels.height / scale).intersection(bounds)
    }

    func startStream(globalRect: CGRect) async -> ScrollFrameStream? {
        guard #available(macOS 12.3, *) else { return nil }
        let bounds = CGDisplayBounds(displayID)
        guard bounds.intersects(globalRect) else { return nil }
        let rect = Self.alignedCaptureRect(globalRect, bounds: bounds, scale: scale)
        guard let (filter, config) = await configuration(for: rect) else { return nil }
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 4
        let bytes = max(1, config.width * config.height * 4)
        let capacity = min(5, max(1, 48 * 1024 * 1024 / bytes))
        let (frames, sink) = AsyncStream.makeStream(of: CGImage.self, bufferingPolicy: .bufferingNewest(capacity))
        let output = ScreenFrameOutput(sink: sink)
        let stream = SCStream(filter: filter, configuration: config, delegate: output)
        let queue = DispatchQueue(label: "iine.scroll.frames", qos: .userInitiated, autoreleaseFrequency: .workItem)
        do {
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
        } catch {
            sink.finish()
            return nil
        }
        sink.onTermination = { [stream, output] _ in
            stream.stopCapture { _ in try? stream.removeStreamOutput(output, type: .screen) }
        }
        return ScrollFrameStream(frames: frames, finish: { sink.finish() })
    }

    @available(macOS 12.3, *)
    private func configuration(for rect: CGRect) async -> (SCContentFilter, SCStreamConfiguration)? {
        do {
            let content: SCShareableContent
            if let cachedContent = cachedContent as? SCShareableContent {
                content = cachedContent
            } else {
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                cachedContent = content
            }

            guard !Task.isCancelled else { return nil }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                cachedContent = nil
                return nil
            }
            let ownApplications = content.applications.filter {
                $0.processID == ProcessInfo.processInfo.processIdentifier
            }
            guard !ownApplications.isEmpty else { return nil }

            let filter = SCContentFilter(
                display: display,
                excludingApplications: ownApplications,
                exceptingWindows: []
            )
            let config = SCStreamConfiguration()
            config.sourceRect = CGRect(
                x: rect.minX - display.frame.minX,
                y: rect.minY - display.frame.minY,
                width: rect.width,
                height: rect.height
            )
            config.width = max(1, Int((rect.width * scale).rounded()))
            config.height = max(1, Int((rect.height * scale).rounded()))
            config.showsCursor = false
            return (filter, config)
        } catch {
            return nil
        }
    }

    @available(macOS 14.0, *)
    private func captureWithScreenCaptureKit(_ rect: CGRect) async -> CGImage? {
        guard let (filter, config) = await configuration(for: rect) else { return nil }
        do {
            return try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
        } catch {
            return nil
        }
    }

    private func captureBelowOwnWindow(_ rect: CGRect) -> CGImage? {
        CGWindowListCreateImage(
            rect,
            .optionOnScreenBelowWindow,
            CGWindowID(excludedWindowNumber),
            [.bestResolution]
        )
    }
}

private actor ScreenCaptureKitGate {
    static let shared = ScreenCaptureKitGate()
    private var inFlight = false

    func capture(_ operation: @Sendable () async -> CGImage?) async -> CGImage? {
        guard !inFlight, !Task.isCancelled else { return nil }
        inFlight = true
        defer { inFlight = false }
        return await operation()
    }
}
