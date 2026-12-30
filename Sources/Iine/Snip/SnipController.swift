import AppKit
import UniformTypeIdentifiers
import IineCore

@MainActor
final class SnipController: NSObject, NSSharingServicePickerDelegate {
    /// 已确定的选区。提交时只记信息，复制 / 保存时才拉标注并合成最终图，
    /// 让标注改动无需重新提交选区。
    private struct PendingRegion {
        let displayID: CGDirectDisplayID
        let viewRect: CGRect
        /// 输出源可以是当前屏冻结帧，也可以是回放中的历史截图。
        let sourceImage: CGImage
        let cropRectPx: CGRect
        let scale: CGFloat
        /// 选区在源屏上的位置，成功输出后写进历史供重复上次区域使用。
        let region: CaptureRegion?
        /// 来源覆盖整屏时留一份整屏帧，回放时铺满屏幕。
        let fullFrame: CGImage?
    }

    /// 打开保存面板时的快照。面板期间其他屏仍可提交，保存只能写这里的内容。
    private struct SaveJob {
        let panel: NSSavePanel
        let image: CGImage
        let displaySize: CGSize
        let region: CaptureRegion?
        let fullFrame: CGImage?
        let annotations: [Annotation]
    }

    /// 翻译任务的设置快照：后端、目标语言与 DeepSeek 模型名。
    private struct TranslationConfig {
        let backend: TranslationBackend
        let targetLanguage: String
        let model: String
        let endpoint: String
    }

    private var windows: [SnipOverlayWindow] = []
    private var shots: [DisplayShot] = []
    private var history: [CaptureHistoryEntry] = []
    private let historyStore: CaptureHistoryStore
    private static let historyLimit = CaptureHistoryMenu.limit
    private var historyGeneration = UUID()
    private struct HistoryRevision {
        let id: UUID
        var needsRendering: Bool
    }
    private var historyRevisions: [Date: HistoryRevision] = [:]
    private var historyPersistence: Task<Void, Never>?
    private var historyPersistenceID = UUID()

    private struct ScrollHistoryState {
        let createdAt: Date
        var submittedAnnotations: [Annotation]?
    }
    var historyCount: Int { history.count }
    /// 菜单栏与验收读取的历史快照，与 `,` `.` 回放共用这一份。
    var historySnapshot: [CaptureHistoryEntry] { history }
    var latestCapture: CaptureHistoryEntry? { history.first.flatMap(renderedHistoryEntry) }
    var isActive: Bool { !windows.isEmpty }
    /// 当前待输出选区，绑定提交它的屏幕。输出请求必须带同一 displayID。
    private var pendingRegions: [CGDirectDisplayID: PendingRegion] = [:]
    private var saveJob: SaveJob?
    private var scrollController: ScrollCaptureController?
    private var scrollPreview: ScrollCapturePreview?
    private var scrollResultWindows: [ScrollResultWindow] = []
    private var scrollHistoryStates: [ObjectIdentifier: ScrollHistoryState] = [:]
    private var scrollHistoryWrites: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var recognitionWindow: RecognitionResultWindow?
    private var barcodeTask: Task<Void, Never>?
    private var barcodeRequestID = UUID()
    var onOpenSettings: ((NSWindow?) -> Void)?
    /// 系统分享面板。展示期间必须持有，否则回调前就被释放。
    private var sharePicker: NSSharingServicePicker?
    /// 快捷保存根目录。验收 harness 注入临时目录，生产用 ~/Pictures/ii ne。
    var quickSaveDirectory: URL?
    /// 中键贴图回调。topLeft 是选区的 CG 全局坐标左上角（主屏左上原点，y 向下），
    /// 与 PinController.pin(at:) 的 --pos 语义一致；选区无屏幕信息时为 nil（贴到鼠标所在屏）。
    /// 返回 false 表示贴图失败，与复制失败一样保留截图会话。
    var onPinImage: ((PasteImage, CGPoint?) -> Bool)?

    /// 延时截屏只跑计时器，到点才抓帧开会话，期间不显示覆盖层。
    private var delayDeadline: Date?
    private var delayTimer: Timer?

    var delayRemainingSeconds: Int? {
        guard let delayDeadline else { return nil }
        return max(0, Int(ceil(delayDeadline.timeIntervalSinceNow)))
    }

    /// 设置存储。验收 harness 可换成独立 suite 的实例。
    var settingsStore = SettingsStore()
    /// 十字光标是否生效。保存面板等场景需要临时恢复箭头。
    private var isCrosshairActive = false

    /// 默认读写真实的 Application Support；验收 harness 注入临时目录，避免读到用户历史。
    init(historyStore: CaptureHistoryStore? = nil) {
        let store = historyStore ?? CaptureHistoryStore(
            directory: CaptureHistoryStore.defaultDirectory(),
            limit: Self.historyLimit
        )
        self.historyStore = store
        if let loaded = try? store.load() {
            self.history = Array(loaded.prefix(Self.historyLimit))
        } else {
            self.history = []
        }
        super.init()
    }

    func start() {
        // 延时中再次触发视为取消，这是 Snipaste 的取舍：第二次按键不该再排一个延时。
        if delayDeadline != nil {
            cancelDelay()
            return
        }
        startSession(pickColor: false, replayIndex: nil, initialRegion: nil, whiteboard: nil)
    }

    /// CLI / URL 入口的白板会话。背景缺省时取设置里的默认背景。
    func startWhiteboard(background: WhiteboardBackground?, activeScreen: Bool) {
        guard windows.isEmpty, delayDeadline == nil else { return }
        let resolved = WhiteboardSession(
            background: background ?? settingsStore.load().whiteboard.background,
            activeScreenOnly: activeScreen
        )
        let label: String
        switch resolved.background {
        case .solid(let color): label = color.hexString
        case .transparent: label = "transparent"
        }
        print("[snip] whiteboard background=\(label) activeScreen=\(activeScreen)")
        startSession(
            pickColor: false,
            replayIndex: nil,
            initialRegion: nil,
            whiteboard: resolved
        )
    }

    func startPickColor() {
        startSession(pickColor: true, replayIndex: nil, initialRegion: nil, whiteboard: nil)
    }

    /// 从菜单历史进入：会话直接停在选中的那张，index 0 为最新。
    func startReplayingHistory(at index: Int) {
        if history.indices.contains(index), let image = history[index].editingImage {
            let entry = history[index]
            presentScrollResult(image, scale: entry.scaleX, annotations: entry.annotations, createdAt: entry.createdAt)
            return
        }
        guard history.indices.contains(index) else { return }
        startSession(pickColor: false, replayIndex: index + 1, initialRegion: nil, whiteboard: nil)
    }

    func startDelayed(seconds: Int) {
        guard DelayCapture.range.contains(seconds) else {
            NSSound.beep()
            return
        }
        guard windows.isEmpty else { return }
        if delayDeadline != nil {
            cancelDelay()
            return
        }
        print("[snip] delay \(seconds)s")
        delayDeadline = Date().addingTimeInterval(TimeInterval(seconds))
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.delayTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        delayTimer = timer
    }

    func cancelDelay() {
        guard delayDeadline != nil || delayTimer != nil else { return }
        delayTimer?.invalidate()
        delayTimer = nil
        delayDeadline = nil
        print("[snip] delay cancelled")
    }

    private func delayTick() {
        guard let deadline = delayDeadline, Date() >= deadline else { return }
        delayTimer?.invalidate()
        delayTimer = nil
        delayDeadline = nil
        startSession(pickColor: false, replayIndex: nil, initialRegion: nil, whiteboard: nil)
    }

    /// 用最顶层普通窗口的矩形开会话；拿不到候选时提示音而不是回退全屏。
    func startActiveWindow() {
        guard windows.isEmpty else { return }
        let all = WindowDetector.onScreenWindows(ownPID: getpid())
        guard let window = ActiveWindow.pick(from: all, ownPID: getpid()),
              let region = makeRegion(containing: window.bounds) else {
            print("[snip] 没有可用的活动窗口")
            NSSound.beep()
            return
        }
        print("[snip] active window \(window.ownerName) rect=\(window.bounds)")
        startSession(pickColor: false, replayIndex: nil, initialRegion: region, whiteboard: nil)
    }

    /// 上次选区映射到鼠标所在屏；没有历史或映射为空时提示音。
    func repeatLastRegion() {
        guard windows.isEmpty else { return }
        guard let last = history.compactMap(\.region).first(where: \.isUsable),
              let displayID = displayUnderMouse() else {
            print("[snip] 重复上次区域失败：没有历史选区")
            NSSound.beep()
            return
        }
        let bounds = CGDisplayBounds(displayID)
        let mapped = RepeatRegion.map(last, onto: bounds)
        guard !mapped.isEmpty else {
            NSSound.beep()
            return
        }
        print("[snip] repeat last region \(mapped)")
        startSession(
            pickColor: false,
            replayIndex: nil,
            initialRegion: CaptureRegion(displayID: displayID, rect: mapped, displayBounds: bounds),
            whiteboard: nil
        )
    }

    private func displayUnderMouse() -> CGDirectDisplayID? {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main,
              let number = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
              ] as? NSNumber else { return nil }
        return number.uint32Value
    }

    /// 窗口矩形可能带阴影、跨屏或贴边；取重叠面积最大的屏并裁到屏内。
    private func makeRegion(containing rect: CGRect) -> CaptureRegion? {
        var best: (id: CGDirectDisplayID, bounds: CGRect, area: CGFloat)?
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber else { continue }
            let id = CGDirectDisplayID(number.uint32Value)
            let bounds = CGDisplayBounds(id)
            let overlap = rect.intersection(bounds)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            if area > (best?.area ?? 0) {
                best = (id, bounds, area)
            }
        }
        guard let best else { return nil }
        let clamped = RectMath.clamp(rect, to: best.bounds)
        guard !clamped.isEmpty else { return nil }
        return CaptureRegion(displayID: best.id, rect: clamped, displayBounds: best.bounds)
    }

    private func startSession(
        pickColor: Bool,
        replayIndex: Int?,
        initialRegion: CaptureRegion?,
        whiteboard: WhiteboardSession?
    ) {
        print("[snip] start called\(pickColor ? " (pick-color)" : "")")
        guard windows.isEmpty else { return }
        guard ScreenCaptureService.hasPermission() else {
            print("[snip] no screen capture permission")
            ScreenCaptureService.requestPermission()
            showPermissionAlert()
            return
        }
        let settings = settingsStore.load()
        // 显式白板会话优先；没有显式请求时由设置里的全局开关决定。
        let activeWhiteboard = whiteboard
            ?? (settings.whiteboard.enabled
                ? WhiteboardSession(background: settings.whiteboard.background)
                : nil)
        let mouse = NSEvent.mouseLocation
        let keyDisplayID = displayUnderMouse()
        let captures = preparedCaptures(
            whiteboard: activeWhiteboard,
            activeDisplayID: keyDisplayID
        )
        guard !captures.isEmpty else {
            showCaptureEmptyAlert()
            return
        }

        shots = []
        pendingRegions.removeAll()
        for shot in captures {
            guard let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
                    .uint32Value == shot.displayID
            }) else {
                print("[snip] warning: displayID=\(shot.displayID) 未匹配到 NSScreen，跳过该屏覆盖层")
                continue
            }
            let window = SnipOverlayWindow(
                screen: screen,
                translucent: activeWhiteboard?.background == .transparent
            )
            let initialHistory = shot.displayID == keyDisplayID ? replayIndex ?? 0 : 0
            let view = OverlayView(
                shot: shot,
                history: history,
                pickColorMode: pickColor,
                initialHistoryIndex: initialHistory,
                whiteboardMode: activeWhiteboard != nil
            )
            view.autoSelectOnCreation = settings.autoSelectOnCreation
            view.onReplayEditableHistory = { [weak self] entry in
                guard let image = entry.editingImage else { return }
                self?.presentScrollResult(image, scale: entry.scaleX,
                    annotations: entry.annotations, createdAt: entry.createdAt)
            }
            view.translationTarget = TranslationTarget(
                rawValue: settings.translationTargetLanguage
            ) ?? .auto
            view.elementDetectionEnabled = settings.detectUIElements
            view.selectionAspectRatio = settings.selectionAspectRatio
            if pickColor {
                view.onPickColor = { [weak self] in self?.cancel() }
            }
            window.contentView = view
            window.makeFirstResponder(window.contentView)
            window.makeKeyAndOrderFront(nil)
            windows.append(window)
            shots.append(shot)
            // 回放同样要等冻结帧入列：自动选中的提交通知会按 displayID 回查。
            if initialHistory > 0 {
                view.selectReplayedHistory()
            }
            // 预置选区必须等 shots 入列：提交通知会按 displayID 回查冻结帧。
            if let initialRegion, initialRegion.displayID == shot.displayID {
                let clamped = RectMath.clamp(initialRegion.rect, to: shot.bounds)
                view.applyInitialSelection(RectMath.toViewRect(
                    globalRect: clamped,
                    displayBounds: shot.bounds,
                    viewHeight: shot.bounds.height
                ))
            }
        }
        if windows.count != captures.count {
            print("[snip] warning: 捕获 \(captures.count) 屏，实际覆盖 \(windows.count) 屏")
        }
        guard !windows.isEmpty else {
            shots.removeAll()
            return
        }
        setCrosshair(true)
        NSApp.activate(ignoringOtherApps: true)
        // 键盘事件交给鼠标所在屏的覆盖层，多屏时 Esc / Enter 落在用户正在看的屏。
        let keyWindow = overlayWindow(for: initialRegion?.displayID)
            ?? windows.first { $0.screen?.frame.contains(mouse) == true } ?? windows.first
        keyWindow?.makeKey()
    }

    /// 白板模式只替换冻结帧，像素尺寸保持不变，裁剪与多屏几何不用改。
    /// --active-screen 时先按光标所在屏过滤，白板会话不会在其余屏留下覆盖层。
    private func preparedCaptures(
        whiteboard: WhiteboardSession?,
        activeDisplayID: CGDirectDisplayID?
    ) -> [DisplayShot] {
        let shots = ScreenCaptureService.captureAllDisplays()
        guard let whiteboard else { return shots }
        let selected = whiteboard.activeScreenOnly
            ? shots.filter { $0.displayID == activeDisplayID }
            : shots
        return selected.map { shot in
            guard let image = WhiteboardImage.make(
                width: shot.image.width,
                height: shot.image.height,
                background: whiteboard.background
            ) else { return shot }
            return DisplayShot(
                displayID: shot.displayID,
                image: image,
                bounds: shot.bounds,
                scale: shot.scale
            )
        }
    }

    func cancel() {
        scrollPreview?.close()
        scrollPreview = nil
        barcodeTask?.cancel()
        barcodeTask = nil
        barcodeRequestID = UUID()
        recognitionWindow?.close()
        recognitionWindow = nil
        // 任何路径退出会话（包括另一块屏的覆盖层右键）都要停掉滚动抓帧循环，
        // 否则覆盖层已关而 timer 仍在抓屏、拼接，直到 App 退出。
        scrollController?.cancel()
        scrollController = nil
        if let job = saveJob {
            saveJob = nil
            job.panel.cancel(nil)
        }
        // 先复位光标：setCrosshair 依赖 windows 里的视图，清空数组后就漏掉了。
        setCrosshair(false)
        for window in windows {
            (window.contentView as? OverlayView)?.endInlineTranslation(republish: false)
            window.orderOut(nil)
        }
        windows.removeAll()
        shots.removeAll()
        pendingRegions.removeAll()
        sharePicker = nil
    }

    // MARK: - 输出

    /// 选区确定：按 displayID 记住选区信息，输出时再合成图像。
    func commitSelection(_ notification: Notification) {
        guard let info = notification.userInfo,
              let viewRect = info[.viewRect] as? CGRect,
              let viewHeight = info[.viewHeight] as? CGFloat,
              let scale = info[.scale] as? CGFloat,
              let displayID = info[.displayID] as? UInt32
        else {
            abortWithError("选区通知缺少必要字段")
            return
        }
        print("[snip] committed displayID=\(displayID) rect=\(viewRect)")

        guard let shot = shots.first(where: { $0.displayID == displayID }) else {
            abortWithError("displayID \(displayID) 没有对应的冻结帧")
            return
        }
        // 新会话带历史回放时，覆盖层给出实际显示图与像素裁剪矩形；旧通知退回冻结帧。
        let sourceImage: CGImage
        if let raw = info[.sourceImage] {
            sourceImage = raw as! CGImage
        } else {
            sourceImage = shot.image
        }
        let cropRectPx = info[.cropRectPx] as? CGRect
            ?? RectMath.imageRect(fromViewRect: viewRect, viewHeight: viewHeight, scale: shot.scale)
        let outputScale = viewRect.width > 0 ? cropRectPx.width / viewRect.width : scale
        let displayBounds = shots.first { $0.displayID == displayID }?.bounds
        let region = displayBounds.map {
            CaptureRegion(
                displayID: displayID,
                rect: RectMath.toGlobalRect(
                    viewRect: viewRect,
                    displayBounds: $0,
                    viewHeight: viewHeight
                ),
                displayBounds: $0
            )
        }
        // 来源是整屏冻结帧时另存一份，回放才能还原选区外的画面。
        let fullFrame: CGImage?
        if let shot = shots.first(where: { $0.displayID == displayID }) {
            let expectedWidth = Int((shot.bounds.width * shot.scale).rounded())
            let expectedHeight = Int((shot.bounds.height * shot.scale).rounded())
            fullFrame = sourceImage.width == expectedWidth && sourceImage.height == expectedHeight
                ? sourceImage
                : nil
        } else {
            fullFrame = nil
        }
        pendingRegions[displayID] = PendingRegion(
            displayID: displayID,
            viewRect: viewRect,
            sourceImage: sourceImage,
            cropRectPx: cropRectPx,
            scale: outputScale,
            region: region,
            fullFrame: fullFrame
        )
    }

    func copyPendingImage(_ notification: Notification) {
        guard let pending = validatedPending(for: notification, action: "复制") else { return }
        let settings = settingsStore.load()
        guard let image = renderPendingOutput(
            pending,
            applyShadow: settings.exportShadow
        ) else {
            abortWithError("合成标注图像失败")
            return
        }
        let optionHeld = (notification.userInfo?[.modifierFlags] as? NSEvent.ModifierFlags)?
            .contains(.option) ?? false
        let copied = settings.copyAsFileTrigger.copiesAsFile(optionHeld: optionHeld)
            ? ClipboardService.copyFile(image, scale: pending.scale)
            : ClipboardService.copyToPasteboard(image, scale: pending.scale)
        guard copied else {
            print("[snip] error: 写入剪贴板失败")
            NSSound.beep()
            return
        }
        print("[snip] copied")
        remember(
            image,
            displaySize: pending.viewRect.size,
            region: pending.region,
            fullFrame: pending.fullFrame,
            annotations: annotations(for: pending)
        )
        cancel()
    }

    /// 中键贴图：不带阴影边距，贴图窗口自身的投影负责观感；位置是选区原位。
    func pinPendingImage(_ notification: Notification) {
        guard let pending = validatedPending(for: notification, action: "贴图") else { return }
        guard let image = renderPendingOutput(pending, applyShadow: false) else {
            abortWithError("合成标注图像失败")
            return
        }
        guard let base = ImageOutput.crop(pending.sourceImage, to: pending.cropRectPx) else { return }
        let paste = PasteImage(
            image: base,
            pointSize: pending.viewRect.size,
            annotations: annotations(for: pending)
        )
        // CaptureRegion.rect 已是主屏左上原点（y 向下）的 CG 全局坐标，原点即选区左上角。
        let topLeft = pending.region?.rect.origin
        guard onPinImage?(paste, topLeft) ?? false else {
            print("[snip] error: 贴图失败")
            NSSound.beep()
            return
        }
        remember(
            image,
            displaySize: pending.viewRect.size,
            region: pending.region,
            fullFrame: pending.fullFrame,
            annotations: annotations(for: pending)
        )
        cancel()
    }

    func handleScrollRequested(_ note: Notification) {
        guard let view = note.object as? OverlayView else { return }
        let shot = view.shot
        guard scrollController == nil else {
            view.showToolbarMessage("请先完成另一块屏幕上的滚动截图")
            return
        }
        guard let window = overlayWindow(for: shot.displayID), window.contentView === view,
              let screen = window.screen, !view.selectionRect.isEmpty else {
            view.showToolbarMessage("无法开始滚动截图")
            return
        }

        let globalRect = RectMath.toGlobalRect(
            viewRect: view.selectionRect,
            displayBounds: shot.bounds,
            viewHeight: view.bounds.height
        )
        guard let firstFrame = captureFrame(for: shot, globalRect: globalRect) else {
            view.showToolbarMessage("无法开始滚动截图")
            return
        }

        let capturer = ScreenScrollFrameCapturer(
            displayID: shot.displayID,
            scale: shot.scale,
            excludedWindowNumber: window.windowNumber
        )
        let controller = ScrollCaptureController(capturer: capturer, globalRect: globalRect)
        let preview = ScrollCapturePreview(
            selection: window.convertToScreen(view.selectionRect),
            screen: screen,
            level: window.level
        )
        scrollPreview = preview
        preview.onTogglePause = { [weak controller, weak window] in
            guard let controller, controller.canTogglePause else { return }
            if controller.isPaused {
                NSApp.activate(ignoringOtherApps: true)
                window?.makeKeyAndOrderFront(nil)
                controller.resume()
            } else {
                controller.pause()
            }
        }
        view.onToggleScrollPause = preview.onTogglePause
        controller.onStateChange = { [weak controller, weak preview, weak view] in
            guard let controller else { return }
            preview?.setPaused(controller.isPaused, enabled: controller.canTogglePause)
            if controller.isFinishing {
                preview?.showMessage("正在合成长图…")
                view?.setScrollingMessage("正在合成长图…")
            } else if controller.isPaused && !controller.canTogglePause {
                preview?.showMessage("正在等待上一帧，可以完成或取消")
                view?.setScrollingMessage("正在等待上一帧")
            } else {
                view?.setScrollingMessage(controller.isPaused ? "滚动截图已暂停" : nil)
            }
        }
        preview.onFinish = { [weak self, weak view] in
            guard let view else { return }
            self?.handleScrollFinishRequested(Notification(name: .snipScrollFinishRequested, object: view))
        }
        preview.onCancel = { [weak self, weak view] in
            guard let view else { return }
            self?.handleScrollCancelRequested(Notification(name: .snipScrollCancelRequested, object: view))
        }
        view.onScrollFocusLost = { [weak controller] in controller?.pause() }
        controller.onUpdate = { [weak view, weak preview] update in
            view?.updateScrollingCapture(preview: update.image, frameCount: update.frameCount, pixelSize: update.pixelSize)
            preview?.update(image: update.image, frames: update.frameCount, pixelSize: update.pixelSize)
        }
        controller.onFinish = { [weak self, weak view, weak controller] image in
            guard let self, let controller, self.scrollController === controller else { return }
            let delta = CGPoint(x: 0, y: controller.firstFrameOriginYPx / shot.scale)
            let annotations = (view?.annotations ?? []).map {
                Annotation(id: $0.id, shape: $0.shape.translated(by: delta), style: $0.style)
            }
            view?.endScrollingCapture()
            self.presentScrollResult(image, scale: shot.scale, annotations: annotations, screen: screen)
        }
        controller.onLimitReached = { [weak view, weak preview] in
            // 滚动阶段工具条隐藏，上限提示画在覆盖层上。
            view?.setScrollingMessage("已达到长图容量上限 · Enter 完成")
            preview?.showMessage("已达到长图容量上限，请点击完成")
        }
        controller.onStalled = { [weak view, weak preview, weak controller] in
            view?.setScrollingMessage("抓帧过慢，已停止 · Enter 完成")
            controller?.pause()
            let canResume = controller?.canTogglePause == true
            preview?.setPaused(true, enabled: canResume)
            preview?.showMessage(canResume ? "抓帧暂停，可继续重试或完成" : "正在等待上一帧，可以完成或取消")
        }
        controller.onFramesMissed = { [weak view, weak preview] in
            view?.setScrollingMessage("画面未接上，请往回滚到预览中的内容")
            preview?.showMessage("请回滚到与预览重叠的位置")
        }
        scrollController = controller
        view.beginScrollingCapture()
        controller.start(firstFrame: firstFrame)
        preview.orderFrontRegardless()
    }

    func handleScrollFinishRequested(_ note: Notification) {
        guard let view = note.object as? OverlayView else { return }
        if let controller = scrollController {
            controller.finish()
        } else {
            view.endScrollingCapture()
        }
    }

    func handleScrollCancelRequested(_ note: Notification) {
        guard let view = note.object as? OverlayView else { return }
        scrollController?.cancel()
        scrollController = nil
        scrollPreview?.close()
        scrollPreview = nil
        view.endScrollingCapture()
        NSApp.activate(ignoringOtherApps: true)
        view.window?.makeKeyAndOrderFront(nil)
    }

    /// 用与滚动期间相同的方式抓首帧，保证拼图与预览同源（不含遮罩）。
    private func captureFrame(for shot: DisplayShot, globalRect: CGRect) -> CGImage? {
        // 全局坐标先换回该屏视图坐标，再交给统一的视图→像素换算。
        let viewRect = RectMath.toViewRect(
            globalRect: globalRect,
            displayBounds: shot.bounds,
            viewHeight: shot.bounds.height
        )
        let cropped = RectMath.imageRect(
            fromViewRect: viewRect,
            viewHeight: shot.bounds.height,
            scale: shot.scale
        )
        return ImageOutput.crop(shot.image, to: cropped)
    }

    private func presentScrollResult(
        _ image: CGImage,
        scale: CGFloat,
        annotations: [Annotation] = [],
        createdAt: Date = Date(),
        screen: NSScreen? = nil
    ) {
        cancel()
        if let existing = scrollResultWindows.first(where: { scrollHistoryStates[ObjectIdentifier($0)]?.createdAt == createdAt }) {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let window = ScrollResultWindow(image: image, scale: scale, annotations: annotations, screen: screen)
        let id = ObjectIdentifier(window)
        let isSaved = history.contains { $0.createdAt == createdAt && $0.annotations == annotations && $0.editingImage != nil }
        scrollHistoryStates[id] = ScrollHistoryState(createdAt: createdAt,
            submittedAnnotations: isSaved ? annotations : nil)
        window.onPin = { [weak self] paste in _ = self?.onPinImage?(paste, nil) }
        window.onRecognize = { [weak self] image, scale, translate, parent in
            self?.presentRecognition(
                image: image, scale: scale, mode: translate ? .translation : .text,
                target: (parent as? ScrollResultWindow)?.translationTarget ?? .auto, parent: parent
            )
        }
        window.onDocumentChange = { [weak self, weak window] _, _ in
            guard let self, let window else { return }
            self.scheduleScrollHistoryWrite(for: window)
        }
        window.onClose = { [weak self, weak window] in
            guard let self, let window else { return }
            self.scrollHistoryWrites[id]?.cancel()
            self.scrollHistoryWrites[id] = nil
            self.saveScrollHistoryIfNeeded(for: window)
            self.scrollResultWindows.removeAll { $0 === window }
            self.scrollHistoryStates[id] = nil
        }
        scrollResultWindows.append(window)
        saveScrollHistoryIfNeeded(for: window)
        window.makeKeyAndOrderFront(nil)
    }

    private func scheduleScrollHistoryWrite(for window: ScrollResultWindow) {
        let id = ObjectIdentifier(window)
        scrollHistoryWrites[id]?.cancel()
        scrollHistoryWrites[id] = nil
        guard let state = scrollHistoryStates[id], state.submittedAnnotations != window.annotations else { return }
        scrollHistoryWrites[id] = Task { [weak self, weak window] in
            do { try await Task.sleep(nanoseconds: 450_000_000) } catch { return }
            guard let self, let window, !Task.isCancelled else { return }
            self.scrollHistoryWrites[id] = nil
            self.saveScrollHistoryIfNeeded(for: window)
        }
    }

    private func saveScrollHistoryIfNeeded(for window: ScrollResultWindow) {
        let id = ObjectIdentifier(window)
        guard var state = scrollHistoryStates[id], state.submittedAnnotations != window.annotations else { return }
        let document = window.document
        state.submittedAnnotations = document.annotations
        scrollHistoryStates[id] = state
        let previousImage = history.first { $0.createdAt == state.createdAt }?.image ?? document.image
        let entry = CaptureHistoryEntry(image: previousImage, displaySize: document.pointSize,
            createdAt: state.createdAt, editingImage: document.image, annotations: document.annotations)
        recordHistory(entry, needsRendering: !document.annotations.isEmpty || previousImage !== document.image)
    }

    func savePendingImage(_ notification: Notification) {
        guard saveJob == nil,
              let pending = validatedPending(for: notification, action: "保存") else { return }
        guard let image = renderPendingOutput(
            pending,
            applyShadow: settingsStore.load().exportShadow
        ) else {
            abortWithError("合成标注图像失败")
            return
        }
        if notification.userInfo?[.quickSave] as? Bool == true {
            quickSave(
                image,
                displaySize: pending.viewRect.size,
                region: pending.region,
                fullFrame: pending.fullFrame,
                annotations: annotations(for: pending)
            )
            return
        }
        let parent = overlayWindow(for: pending.displayID) ?? NSApp.keyWindow ?? windows.first
        guard let parent else {
            abortWithError("没有可用的覆盖窗口")
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = ImageOutput.defaultFileName()
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first

        saveJob = SaveJob(
            panel: panel,
            image: image,
            displaySize: pending.viewRect.size,
            region: pending.region,
            fullFrame: pending.fullFrame,
            annotations: annotations(for: pending)
        )
        // 保存面板里需要可见鼠标
        setCrosshair(false)
        panel.beginSheetModal(for: parent) { [weak self] response in
            MainActor.assumeIsolated {
                self?.finishSave(response)
            }
        }
    }

    /// 分享：与复制同一张导出图，交给系统分享选择器。
    func sharePendingImage(_ notification: Notification) {
        guard let pending = validatedPending(for: notification, action: "分享") else { return }
        guard let image = renderPendingOutput(
            pending,
            applyShadow: settingsStore.load().exportShadow
        ) else {
            abortWithError("合成标注图像失败")
            return
        }
        let pointSize = CGSize(
            width: CGFloat(image.width) / pending.scale,
            height: CGFloat(image.height) / pending.scale
        )
        let shareImage = NSImage(cgImage: image, size: pointSize)
        guard !NSSharingService.sharingServices(forItems: [shareImage]).isEmpty else {
            print("[snip] 没有可用的分享服务")
            NSSound.beep()
            return
        }
        guard let view = overlayWindow(for: pending.displayID)?.contentView as? OverlayView else {
            abortWithError("没有可用的覆盖窗口")
            return
        }
        let picker = NSSharingServicePicker(items: [shareImage])
        picker.delegate = self
        sharePicker = picker
        picker.show(relativeTo: view.selectionRect, of: view, preferredEdge: .minY)
    }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        DispatchQueue.main.async { [weak self] in
            if self?.sharePicker === sharingServicePicker { self?.sharePicker = nil }
        }
    }

    func recognizeTextPending(_ notification: Notification) {
        guard let pending = validatedPending(for: notification, action: "识别文字"),
              let image = renderPendingOutput(pending, applyShadow: false) else { return }
        let parent = overlayWindow(for: pending.displayID)
        let target = (parent?.contentView as? OverlayView)?.translationTarget ?? .auto
        presentRecognition(image: image, scale: pending.scale, mode: .text, target: target, parent: parent)
    }

    func presentRecognition(
        image: CGImage,
        scale: CGFloat,
        mode: RecognitionResultWindow.Mode,
        target: TranslationTarget = .auto,
        parent: NSWindow?
    ) {
        recognitionWindow?.close()
        let panel = RecognitionResultWindow(
            image: image, scale: scale, mode: mode, target: target,
            translator: { [weak self] text, target in
                guard let self else { throw CancellationError() }
                let provider = self.translationProvider(for: self.translationConfig())
                return try await provider.translate(text, to: TranslationTargetResolver.resolve(target, text: text))
            },
            rewriter: { [weak self] text, options in
                guard let self else { throw CancellationError() }
                let config = self.translationConfig()
                return try await DeepSeekTranslationProvider(model: config.model, endpoint: config.endpoint)
                    .rewrite(text, options: options)
            }
        )
        if let overlay = parent?.contentView as? OverlayView {
            panel.onReselect = { [weak overlay] in overlay?.reselectRegion() }
        }
        panel.onOpenSettings = { [weak self, weak panel] in self?.onOpenSettings?(panel?.window) }
        panel.onClose = { [weak self, weak panel] in
            if self?.recognitionWindow === panel { self?.recognitionWindow = nil }
        }
        recognitionWindow = panel
        panel.show(relativeTo: parent)
    }

    /// 识别选区里的二维码 / 条形码。
    func scanBarcodePending(_ notification: Notification) {
        guard let pending = validatedPending(for: notification, action: "识别码") else { return }
        guard let image = renderPendingOutput(pending, applyShadow: false) else {
            NSSound.beep()
            return
        }
        barcodeTask?.cancel()
        barcodeRequestID = UUID()
        let requestID = barcodeRequestID
        let displayID = pending.displayID
        (overlayWindow(for: displayID)?.contentView as? OverlayView)?.showBusyMessage("识别码中…")
        barcodeTask = Task { [weak self] in
            let payload = await BarcodeScanner.scanFirstPayloadAsync(in: image)
            guard !Task.isCancelled, let self, self.barcodeRequestID == requestID else { return }
            (self.overlayWindow(for: displayID)?.contentView as? OverlayView)?.hideBusyMessage()
            self.finishBarcodeScan(payload, displayID: displayID)
            self.barcodeTask = nil
        }
    }

    private func finishBarcodeScan(_ payload: String?, displayID: UInt32) {
        guard let payload, !payload.isEmpty else {
            (overlayWindow(for: displayID)?.contentView as? OverlayView)?
                .showToolbarMessage("没有识别到二维码或条形码，请调整选区")
            return
        }
        guard ClipboardService.copyString(payload) else {
            print("[snip] error: 识别结果写入剪贴板失败")
            NSSound.beep()
            return
        }
        print("[snip] 识别码 \(payload.count) 字符")
        (overlayWindow(for: displayID)?.contentView as? OverlayView)?
            .showToolbarMessage("识别码已复制")
    }

    func translatePendingImage(_ notification: Notification, provider: (any TranslationProvider)? = nil) {
        guard let pending = validatedPending(for: notification, action: "翻译"),
              let view = overlayWindow(for: pending.displayID)?.contentView as? OverlayView else { return }
        guard let image = renderPendingOutput(pending, applyShadow: false) else {
            view.showToolbarMessage("无法读取选区，请重新框选")
            return
        }
        view.beginInlineTranslation(image: image, cropRectPx: pending.cropRectPx, target: view.translationTarget,
            provider: provider ?? translationProvider(for: translationConfig()))
    }

    /// Settings 未标 Sendable，跨线程只取翻译要用的三个值。
    private func translationConfig() -> TranslationConfig {
        let settings = settingsStore.load()
        return TranslationConfig(
            backend: settings.translationBackend,
            targetLanguage: settings.translationTargetLanguage,
            model: settings.deepSeekModel,
            endpoint: settings.translationEndpoint
        )
    }

    private func translationProvider(for config: TranslationConfig) -> TranslationProvider {
        switch config.backend {
        case .system: return SystemTranslationProvider()
        case .deepSeek:
            return DeepSeekTranslationProvider(model: config.model, endpoint: config.endpoint)
        }
    }



    private func finishSave(_ response: NSApplication.ModalResponse) {
        guard let job = saveJob else { return }
        saveJob = nil
        let url = job.panel.url
        guard response == .OK else {
            print("[snip] save cancelled")
            resumeSessionAfterSavePanel()
            return
        }
        guard let url else {
            print("[snip] error: 保存面板未返回路径")
            NSSound.beep()
            resumeSessionAfterSavePanel()
            return
        }
        guard let data = ImageOutput.pngData(from: job.image) else {
            print("[snip] error: PNG 编码失败")
            NSSound.beep()
            resumeSessionAfterSavePanel()
            return
        }
        do {
            try data.write(to: url)
            print("[snip] saved to \(url.path)")
            remember(
                job.image,
                displaySize: job.displaySize,
                region: job.region,
                fullFrame: job.fullFrame,
                annotations: job.annotations
            )
            cancel()
        } catch {
            print("[snip] error: 写入 \(url.path) 失败: \(error.localizedDescription)")
            NSSound.beep()
            resumeSessionAfterSavePanel()
        }
    }

    private func resumeSessionAfterSavePanel() {
        guard !windows.isEmpty else { return }
        setCrosshair(true)
    }

    /// ⌘ + 保存按钮：直接写快捷保存目录，成功路径与面板保存一致，只是不弹面板。
    private func quickSave(
        _ image: CGImage,
        displaySize: CGSize,
        region: CaptureRegion?,
        fullFrame: CGImage?,
        annotations: [Annotation] = []
    ) {
        guard let data = ImageOutput.pngData(from: image) else {
            print("[snip] error: PNG 编码失败")
            NSSound.beep()
            resumeSessionAfterSavePanel()
            return
        }
        let store = quickSaveDirectory.map { QuickSaveStore(directory: $0) } ?? QuickSaveStore()
        do {
            let url = try store.write(data)
            print("[snip] quick saved to \(url.path)")
            remember(
                image,
                displaySize: displaySize,
                region: region,
                fullFrame: fullFrame,
                annotations: annotations
            )
            NSSound(named: "Glass")?.play()
            cancel()
        } catch {
            print("[snip] error: 快捷保存失败: \(error.localizedDescription)")
            NSSound.beep()
            resumeSessionAfterSavePanel()
        }
    }

    // MARK: - 命令行

    func copyLatestCapture() {
        guard let entry = recentCaptureOrReport("复制") else { return }
        guard ClipboardService.copyToPasteboard(entry.image, scale: entry.scaleX) else {
            print("[cli] error: 最近截图写入剪贴板失败")
            NSSound.beep()
            return
        }
        print("[cli] 最近截图已复制")
    }

    func saveLatestCapture(to path: String) {
        guard let entry = recentCaptureOrReport("保存") else { return }
        guard let data = ImageOutput.pngData(from: entry.image) else {
            print("[cli] error: PNG 编码失败")
            NSSound.beep()
            return
        }
        let url = URL(fileURLWithPath: path)
        do {
            try data.write(to: url)
            print("[cli] 最近截图已保存到 \(url.path)")
        } catch {
            print("[cli] error: 写入 \(url.path) 失败: \(error.localizedDescription)")
            NSSound.beep()
        }
    }

    func quickSaveLatestCapture() {
        guard let entry = recentCaptureOrReport("快捷保存") else { return }
        guard let data = ImageOutput.pngData(from: entry.image) else {
            print("[cli] error: PNG 编码失败")
            NSSound.beep()
            return
        }
        let store = quickSaveDirectory.map { QuickSaveStore(directory: $0) } ?? QuickSaveStore()
        do {
            let url = try store.write(data)
            print("[cli] 最近截图已快捷保存到 \(url.path)")
            NSSound(named: "Glass")?.play()
        } catch {
            print("[cli] error: 快捷保存失败: \(error.localizedDescription)")
            NSSound.beep()
        }
    }

    /// 全屏抓取后逐屏识别，命中第一条结果就写入剪贴板。
    func scanScreenForBarcode() {
        guard ScreenCaptureService.hasPermission() else {
            print("[snip] no screen capture permission")
            ScreenCaptureService.requestPermission()
            showPermissionAlert()
            return
        }
        let previous = barcodeTask
        previous?.cancel()
        barcodeRequestID = UUID()
        let id = barcodeRequestID
        barcodeTask = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, self?.barcodeRequestID == id else { return }
            let captures = ScreenCaptureService.captureAllDisplays()
            guard !captures.isEmpty else {
                self?.showCaptureEmptyAlert()
                self?.barcodeTask = nil
                return
            }
            var payload: String?
            for capture in captures {
                guard !Task.isCancelled else { return }
                if let found = await BarcodeScanner.scanFirstPayloadAsync(in: capture.image) {
                    payload = found
                    break
                }
            }
            guard !Task.isCancelled, let self, self.barcodeRequestID == id else { return }
            self.barcodeTask = nil
            self.finishScreenBarcodeScan(payload)
        }
    }

    private func finishScreenBarcodeScan(_ payload: String?) {
        guard let payload, !payload.isEmpty else {
            print("[cli] 屏幕上没有识别到二维码 / 条形码")
            NSSound.beep()
            return
        }
        guard ClipboardService.copyString(payload) else {
            print("[cli] error: 识别结果写入剪贴板失败")
            NSSound.beep()
            return
        }
        print("[cli] 识别码 \(payload.count) 字符")
    }

    private func recentCaptureOrReport(_ action: String) -> CaptureHistoryEntry? {
        guard let entry = latestCapture else {
            print("[cli] \(action)失败：没有可用的最近截图")
            NSSound.beep()
            return nil
        }
        return entry
    }

    private func abortWithError(_ message: String) {
        print("[snip] error: \(message)")
        NSSound.beep()
        cancel()
    }

    /// 复制 / 保存 / 分享共用的最终图合成：输出源裁剪 + 该屏画布上的标注。
    /// 阴影边距按输出像素缩放，24pt / 12pt 在 Retina 上仍是观感一致的尺寸。
    /// 某个选区当前的标注。历史条目要连同标注一起存，回放才能还原。
    private func annotations(for pending: PendingRegion) -> [Annotation] {
        (overlayWindow(for: pending.displayID)?.contentView as? OverlayView)?.annotations ?? []
    }

    private func renderPendingOutput(_ pending: PendingRegion, applyShadow: Bool) -> CGImage? {
        let annotations = annotations(for: pending)
        guard let rendered = AnnotationExport.flatten(
            base: pending.sourceImage,
            cropRectPx: pending.cropRectPx,
            annotations: annotations,
            scale: pending.scale
        ) else { return nil }
        guard applyShadow else { return rendered }
        return ImageShadow.apply(
            to: rendered,
            margin: ImageShadow.defaultMargin * pending.scale,
            blur: ImageShadow.defaultBlur * pending.scale
        )
    }

    func remember(
        _ image: CGImage,
        displaySize: CGSize,
        region: CaptureRegion?,
        fullFrame: CGImage? = nil,
        annotations: [Annotation] = []
    ) {
        recordHistory(CaptureHistoryEntry(image: image, displaySize: displaySize, region: region,
            fullFrame: fullFrame, annotations: annotations), needsRendering: false)
    }

    private func recordHistory(_ entry: CaptureHistoryEntry, needsRendering: Bool) {
        history.removeAll { $0.createdAt == entry.createdAt }
        history.insert(entry, at: 0)
        if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
        let retainedDates = Set(history.map(\.createdAt))
        historyRevisions = historyRevisions.filter { retainedDates.contains($0.key) }
        let version = UUID()
        historyRevisions[entry.createdAt] = HistoryRevision(id: version, needsRendering: needsRendering)
        persistHistory(createdAt: entry.createdAt, version: version)
    }

    private func persistHistory(createdAt: Date, version: UUID) {
        let previous = historyPersistence
        let generation = historyGeneration
        let persistenceID = UUID()
        historyPersistenceID = persistenceID
        let store = historyStore
        historyPersistence = Task { [weak self] in
            await previous?.value
            guard let self, self.historyGeneration == generation,
                  self.historyRevisions[createdAt]?.id == version,
                  let entry = self.history.first(where: { $0.createdAt == createdAt }) else { return }
            let needsRendering = self.historyRevisions[createdAt]?.needsRendering == true
            let result = await Task.detached(priority: .utility) {
                Result {
                    try autoreleasepool {
                        let output = try Self.preparedHistoryEntry(entry, needsRendering: needsRendering)
                        return try store.append(output, replacing: createdAt)
                    }
                }
            }.value
            guard self.historyGeneration == generation, self.historyRevisions[createdAt]?.id == version else { return }
            switch result {
            case .success(let compact):
                if let index = self.history.firstIndex(where: { $0.createdAt == createdAt }) {
                    self.history[index] = compact
                }
                self.historyRevisions[createdAt]?.needsRendering = false
            case .failure(let error):
                print("[history] 历史保存失败，本次截图仍可回放：\(error.localizedDescription)")
                for id in self.scrollHistoryStates.keys {
                    if self.scrollHistoryStates[id]?.createdAt == createdAt {
                        self.scrollHistoryStates[id]?.submittedAnnotations = nil
                    }
                }
            }
            if self.historyPersistenceID == persistenceID { self.historyPersistence = nil }
        }
    }

    nonisolated private static func preparedHistoryEntry(_ entry: CaptureHistoryEntry, needsRendering: Bool) throws -> CaptureHistoryEntry {
        guard needsRendering, let base = entry.editingImage else { return entry }
        let image: CGImage
        if entry.annotations.isEmpty {
            image = base
        } else {
            let rect = CGRect(x: 0, y: 0, width: base.width, height: base.height)
            guard let rendered = AnnotationExport.flatten(base: base, cropRectPx: rect,
                annotations: entry.annotations, scale: entry.displaySize.width > 0 ? CGFloat(base.width) / entry.displaySize.width : 1) else {
                throw CaptureHistoryStore.StoreError.pngEncodingFailed
            }
            image = rendered
        }
        return CaptureHistoryEntry(image: image, displaySize: entry.displaySize, createdAt: entry.createdAt,
            region: entry.region, fullFrame: entry.fullFrame, editingImage: base, annotations: entry.annotations)
    }

    private func renderedHistoryEntry(_ entry: CaptureHistoryEntry) -> CaptureHistoryEntry? {
        try? Self.preparedHistoryEntry(entry, needsRendering: historyRevisions[entry.createdAt]?.needsRendering == true)
    }

    func clearHistory() {
        for window in scrollResultWindows { window.canvas.finishEditing() }
        for task in scrollHistoryWrites.values { task.cancel() }
        scrollHistoryWrites.removeAll()
        for window in scrollResultWindows {
            scrollHistoryStates[ObjectIdentifier(window)]?.submittedAnnotations = window.annotations
        }
        historyGeneration = UUID()
        historyRevisions.removeAll()
        history.removeAll()
        let previous = historyPersistence
        let store = historyStore
        let persistenceID = UUID()
        historyPersistenceID = persistenceID
        historyPersistence = Task { [weak self] in
            await previous?.value
            let result = await Task.detached(priority: .utility) {
                Result { try store.clear() }
            }.value
            if case .failure(let error) = result {
                print("[history] 清空历史失败：\(error.localizedDescription)")
            }
            if self?.historyPersistenceID == persistenceID { self?.historyPersistence = nil }
        }
    }

    func waitForHistoryPersistence() async {
        for window in scrollResultWindows { window.canvas.finishEditing() }
        for task in scrollHistoryWrites.values { task.cancel() }
        scrollHistoryWrites.removeAll()
        for window in scrollResultWindows { saveScrollHistoryIfNeeded(for: window) }
        while let task = historyPersistence {
            let id = historyPersistenceID
            await task.value
            if historyPersistenceID == id { return }
        }
    }

    /// 复制 / 保存 / 识别共用：取本屏待输出选区，核对请求来源。
    private func validatedPending(
        for notification: Notification,
        action: String
    ) -> PendingRegion? {
        guard let displayID = notification.userInfo?[.displayID] as? UInt32,
              let pending = pendingRegions[displayID],
              let view = overlayWindow(for: displayID)?.contentView as? OverlayView,
              view.selectionRect == pending.viewRect else {
            print("[snip] \(action)请求缺少本屏有效选区")
            NSSound.beep()
            return nil
        }
        return pending
    }

    private func overlayWindow(for displayID: UInt32?) -> SnipOverlayWindow? {
        guard let displayID else { return nil }
        return windows.first {
            ($0.contentView as? OverlayView)?.shot.displayID == displayID
        }
    }

    // MARK: - 光标

    // 十字光标通过 cursor rect 实现，不能调用 NSCursor.hide：
    // hide 会把光标整个藏掉，且是进程级计数，恢复不当时光标永久消失。
    private func setCrosshair(_ active: Bool) {
        guard isCrosshairActive != active else { return }
        isCrosshairActive = active
        for window in windows {
            guard let view = window.contentView as? OverlayView else { continue }
            view.showsCrosshair = active
        }
        if active {
            NSCursor.crosshair.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    private func showPermissionAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "需要屏幕录制权限"
        alert.informativeText = "请在 系统设置 → 隐私与安全性 → 屏幕录制 中勾选 ii ne，然后重启 ii ne 后重试。"
        alert.runModal()
    }

    /// 有权限却拿不到图像是另一类故障，不能继续提示去开权限。
    private func showCaptureEmptyAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "屏幕捕获返回空"
        alert.informativeText = "已获得屏幕录制权限，但系统没有返回任何屏幕图像。请重启 ii ne 后重试；若仍失败，请在 系统设置 → 隐私与安全性 → 屏幕录制 中取消勾选再重新勾选 ii ne。"
        alert.runModal()
    }
}
