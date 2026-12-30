import AppKit
import IineCore

struct ScrollCaptureUpdate {
    let image: CGImage
    let pixelSize: CGSize
    let frameCount: Int
}

@MainActor
final class ScrollCaptureController {
    var onUpdate: ((ScrollCaptureUpdate) -> Void)?
    var onFinish: ((CGImage) -> Void)?
    var onLimitReached: (() -> Void)?
    var onStalled: (() -> Void)?
    var onFramesMissed: (() -> Void)?
    var onStateChange: (() -> Void)?

    private enum Phase { case stopped, running, paused, limited, finishing }
    private struct CaptureAttempt {
        let id: UUID
        let worker: Task<Void, Never>
    }

    private let capturer: any ScrollFrameCapturing
    private let globalRect: CGRect
    private let interval: TimeInterval
    private let captureTimeout: TimeInterval
    private var engine = ScrollCaptureEngine()
    private let workQueue = DispatchQueue(label: "iine.scroll.engine", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var phase: Phase = .stopped { didSet { onStateChange?() } }
    private var generation = UUID()
    private var timer: Timer?
    private var streamTask: Task<Void, Never>?
    private var stream: ScrollFrameStream?
    private var streamStartup: Task<Void, Never>?
    private var captureAttempt: CaptureAttempt?
    private var timeoutTask: Task<Void, Never>?
    private var processingID: UUID?
    private var slowCaptureCount = 0
    private var nilCaptureCount = 0
    private var pendingPreview: Task<Void, Never>?
    private var showingMissedFrames = false
    private(set) var firstFrameOriginYPx: CGFloat = 0
    nonisolated private static let missedFrameHintThreshold = 3
    nonisolated private static let previewMaximumDimension = 1024

    var isPaused: Bool { phase == .paused }
    var isFinishing: Bool { phase == .finishing }
    var canTogglePause: Bool { phase == .running || (phase == .paused && captureAttempt == nil) }

    init(capturer: any ScrollFrameCapturing, globalRect: CGRect, interval: TimeInterval = 1.0 / 30,
         captureTimeout: TimeInterval = 2) {
        self.capturer = capturer
        self.globalRect = globalRect
        self.interval = max(0.01, interval)
        self.captureTimeout = max(0.01, captureTimeout)
    }

    deinit {
        pendingPreview?.cancel()
        streamStartup?.cancel()
        streamTask?.cancel()
        stream?.finish()
        timer?.invalidate()
        timeoutTask?.cancel()
        captureAttempt?.worker.cancel()
    }

    func start(firstFrame: CGImage) {
        invalidateCapture()
        firstFrameOriginYPx = 0
        phase = captureAttempt == nil ? .running : .paused
        showingMissedFrames = false
        slowCaptureCount = 0
        nilCaptureCount = 0
        let id = generation
        let engine = ScrollCaptureEngine()
        self.engine = engine
        let workID = UUID()
        processingID = workID
        workQueue.async { [weak self] in
            let state = engine.start(first: firstFrame)
            let image = engine.preview(maxDimension: Self.previewMaximumDimension)
            let size = engine.pixelSize
            Task { @MainActor in
                guard let self else { return }
                if self.processingID == workID { self.processingID = nil }
                guard self.generation == id, self.phase == .running || self.phase == .paused else { return }
                self.report(state, preview: image, pixelSize: size)
                if self.phase == .paused { self.onStalled?() }
            }
        }
        if phase == .running { startCapturing() }
    }

    func pause() {
        guard phase == .running else { return }
        invalidateCapture()
        phase = .paused
    }

    func resume() {
        guard phase == .paused else { return }
        guard captureAttempt == nil else {
            onStalled?()
            return
        }
        generation = UUID()
        phase = .running
        nilCaptureCount = 0
        slowCaptureCount = 0
        startCapturing()
    }

    func finish() {
        guard phase == .running || phase == .paused || phase == .limited else { return }
        let captureLastFrame = phase == .running
        timer?.invalidate()
        timer = nil
        phase = .finishing
        if let stream {
            // 关闭输入后先处理缓冲中的过渡帧，避免直接跳到末屏。
            stream.finish()
            return
        }
        stopStream()
        // 用户滚动后立即点完成时，最后一屏可能还在抓取，或尚未到下一次计时器触发。
        if captureLastFrame {
            if captureAttempt == nil { requestFrame() }
        } else {
            compose(finalFrame: nil)
        }
    }

    private func compose(finalFrame: CGImage?) {
        invalidateCapture()
        let id = generation
        let engine = self.engine
        workQueue.async { [weak self] in
            if let finalFrame { engine.consume(frame: finalFrame, isFinal: true) }
            let image = engine.image
            let originY = engine.firstFrameOriginYPx
            ScrollDebug.log("finish height=\(image?.height ?? 0) frames=\(engine.frameCount)")
            ScrollDebug.save(image, name: "result.png")
            Task { @MainActor in
                guard let self, self.generation == id, self.phase == .finishing else { return }
                self.processingID = nil
                guard let image else {
                    self.phase = .paused
                    self.onStalled?()
                    return
                }
                self.firstFrameOriginYPx = originY
                self.phase = .stopped
                self.engine = ScrollCaptureEngine()
                self.onFinish?(image)
            }
        }
    }

    func cancel() {
        invalidateCapture()
        phase = .stopped
        processingID = nil
        engine = ScrollCaptureEngine()
    }

    private func startCapturing() {
        let id = generation
        let capturer = self.capturer
        let rect = globalRect
        streamStartup = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 750_000_000) } catch { return }
            guard let self, self.generation == id, self.phase == .running else { return }
            self.stopStream()
            self.scheduleTimer()
        }
        streamTask = Task { [weak self] in
            let stream = await capturer.startStream(globalRect: rect)
            guard !Task.isCancelled, self?.generation == id, self?.phase == .running else {
                stream?.finish()
                return
            }
            if let stream {
                self?.stream = stream
                for await frame in stream.frames {
                    guard !Task.isCancelled, self?.generation == id else { return }
                    self?.streamStartup?.cancel()
                    self?.streamStartup = nil
                    // 等待本帧拼接后再读下一帧，唯一的积压点是有上限的帧缓冲。
                    await withCheckedContinuation { continuation in
                        guard let self else { continuation.resume(); return }
                        self.processFrame(frame, generation: id, completion: continuation)
                    }
                }
            }
            guard !Task.isCancelled, let self, self.generation == id else { return }
            self.streamStartup?.cancel()
            self.streamStartup = nil
            self.stream = nil
            self.streamTask = nil
            if self.phase == .finishing { self.requestFrame() }
            else if self.phase == .running { self.scheduleTimer() }
        }
    }

    private func stopStream() {
        streamStartup?.cancel()
        streamStartup = nil
        streamTask?.cancel()
        streamTask = nil
        stream?.finish()
        stream = nil
    }

    private func scheduleTimer() {
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func invalidateCapture() {
        stopStream()
        pendingPreview?.cancel()
        pendingPreview = nil
        timer?.invalidate()
        timer = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        captureAttempt?.worker.cancel()
        generation = UUID()
    }

    private func tick() {
        guard phase == .running, captureAttempt == nil, processingID == nil else { return }
        requestFrame()
    }

    private func requestFrame() {
        let id = UUID()
        let generation = self.generation
        let capturer = self.capturer
        let rect = globalRect
        let started = ProcessInfo.processInfo.systemUptime
        let worker = Task { [weak self] in
            let frame = await capturer.capture(globalRect: rect)
            self?.captured(frame, attemptID: id, generation: generation, started: started,
                           cancelled: Task.isCancelled)
        }
        captureAttempt = CaptureAttempt(id: id, worker: worker)
        let timeout = captureTimeout
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
            catch { return }
            guard let self, self.captureAttempt?.id == id, self.generation == generation else { return }
            if self.phase == .finishing {
                self.compose(finalFrame: nil)
                return
            }
            guard self.phase == .running else { return }
            self.pause()
            self.onStalled?()
        }
    }

    private func captured(_ frame: CGImage?, attemptID: UUID, generation: UUID,
                          started: TimeInterval, cancelled: Bool) {
        guard captureAttempt?.id == attemptID else { return }
        captureAttempt = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        if phase == .paused { onStateChange?() }
        guard !cancelled, self.generation == generation else { return }
        if phase == .finishing {
            compose(finalFrame: frame)
            return
        }
        guard phase == .running else { return }
        guard let frame else {
            nilCaptureCount += 1
            if nilCaptureCount >= 3 { pause(); onStalled?() }
            return
        }
        nilCaptureCount = 0
        slowCaptureCount = ProcessInfo.processInfo.systemUptime - started > 1 ? slowCaptureCount + 1 : 0
        if slowCaptureCount >= 3 { pause(); onStalled?(); return }
        processFrame(frame, generation: generation)
    }

    private func processFrame(_ frame: CGImage, generation: UUID, completion: CheckedContinuation<Void, Never>? = nil) {
        let engine = self.engine
        let workID = UUID()
        processingID = workID
        workQueue.async { [weak self] in
            let state = engine.consume(frame: frame)
            let size = engine.pixelSize
            let misses = engine.consecutiveMisses
            let preview = state?.reachedLimit == true ? engine.preview(maxDimension: Self.previewMaximumDimension) : nil
            if ScrollDebug.isEnabled {
                let offset = engine.lastEstimate.map { String(format: "%.0f", $0.offsetPx) } ?? "nil"
                ScrollDebug.log("frame \(frame.width)x\(frame.height) offset=\(offset) frames=\(engine.frameCount) height=\(Int(size.height))")
                ScrollFrameDump.save(frame)
            }
            Task { @MainActor in
                defer { completion?.resume() }
                guard let self, self.processingID == workID else { return }
                self.processingID = nil
                guard self.generation == generation, self.phase == .running else { return }
                if misses == Self.missedFrameHintThreshold {
                    self.showingMissedFrames = true
                    self.onFramesMissed?()
                }
                guard let state else { return }
                if state.reachedLimit {
                    self.report(state, preview: preview, pixelSize: size)
                } else if state.changed || self.showingMissedFrames {
                    self.showingMissedFrames = false
                    self.schedulePreview()
                }
            }
        }
    }

    /// 连续滚动期间合并刷新，停下后也会显示最后一次追加的内容。
    private func schedulePreview() {
        guard pendingPreview == nil else { return }
        let id = generation
        pendingPreview = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 66_000_000) } catch { return }
            guard let self, self.generation == id, self.phase == .running else { return }
            let engine = self.engine
            self.workQueue.async { [weak self] in
                let size = engine.pixelSize
                let count = engine.frameCount
                let preview = engine.preview(maxDimension: Self.previewMaximumDimension)
                Task { @MainActor in
                    guard let self, self.generation == id else { return }
                    self.pendingPreview = nil
                    guard let preview, self.phase == .running, !self.showingMissedFrames else { return }
                    self.onUpdate?(ScrollCaptureUpdate(image: preview, pixelSize: size, frameCount: count))
                }
            }
        }
    }

    private func report(_ state: ScrollStitchState, preview: CGImage?, pixelSize: CGSize) {
        let reportedGeneration = generation
        if let preview {
            onUpdate?(ScrollCaptureUpdate(image: preview, pixelSize: pixelSize, frameCount: state.frameCount))
        }
        guard generation == reportedGeneration else { return }
        if state.reachedLimit {
            invalidateCapture()
            phase = .limited
            onLimitReached?()
        }
    }

}

private enum ScrollFrameDump {
    private static let lock = NSLock()
    private static var count = 0

    static func save(_ image: CGImage) {
        lock.lock()
        guard count < 24 else { lock.unlock(); return }
        count += 1
        let index = count
        lock.unlock()
        ScrollDebug.save(image, name: String(format: "frame-%02d.png", index))
    }
}

@MainActor
final class ScrollCapturePreview: NSPanel {
    var onTogglePause: (() -> Void)?
    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?
    private let imageView = NSImageView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "滚动页面以捕获更多内容")
    private let sizeLabel = NSTextField(labelWithString: "")
    private let pauseButton = NSButton(title: "暂停", target: nil, action: nil)

    init(selection: CGRect, screen: NSScreen, level: NSWindow.Level) {
        let size = NSSize(width: 220, height: 320)
        let visible = screen.visibleFrame
        var x = selection.maxX + 12
        if x + size.width > visible.maxX { x = selection.minX - size.width - 12 }
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
        let y = min(max(selection.maxY - size.height, visible.minY + 8), visible.maxY - size.height - 8)
        super.init(contentRect: NSRect(origin: NSPoint(x: x, y: y), size: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.level = NSWindow.Level(rawValue: level.rawValue + 1)
        isReleasedWhenClosed = false
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        appearance = NSAppearance(named: .darkAqua)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.97).cgColor
        content.layer?.cornerRadius = 10
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.frame = NSRect(x: 12, y: 104, width: 196, height: 202)
        sizeLabel.frame = NSRect(x: 12, y: 81, width: 196, height: 20)
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        statusLabel.frame = NSRect(x: 12, y: 45, width: 196, height: 34)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        let finish = NSButton(title: "完成", target: self, action: #selector(finishCapture))
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelCapture))
        pauseButton.target = self
        pauseButton.action = #selector(togglePause)
        for (index, button) in [pauseButton, finish, cancel].enumerated() {
            button.bezelStyle = .rounded
            button.frame = NSRect(x: 10 + index * 67, y: 10, width: 66, height: 28)
            content.addSubview(button)
        }
        content.addSubview(imageView)
        content.addSubview(sizeLabel)
        content.addSubview(statusLabel)
        contentView = content
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func update(image: CGImage, frames: Int, pixelSize: CGSize) {
        imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        sizeLabel.stringValue = "\(Int(pixelSize.width)) × \(Int(pixelSize.height)) px · \(frames) 帧"
        statusLabel.stringValue = "继续滚动，或点击完成保留长图"
    }

    func showMessage(_ text: String) { statusLabel.stringValue = text }
    func setPaused(_ paused: Bool, enabled: Bool = true) {
        pauseButton.isEnabled = enabled
        pauseButton.title = paused ? "继续" : "暂停"
        statusLabel.stringValue = paused ? "已暂停，当前长图已保留" : "继续滚动，或点击完成保留长图"
    }

    @objc private func togglePause() { onTogglePause?() }
    @objc private func finishCapture() { onFinish?() }
    @objc private func cancelCapture() { onCancel?() }
}
