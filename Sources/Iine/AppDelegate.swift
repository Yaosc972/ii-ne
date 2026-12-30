import AppKit
import IineCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItemController: StatusItemController?
    private let hotkeyManager = HotkeyManager()
    private let functionKeyMonitor = FunctionKeyMonitor()
    private let fixedHotkeyManager = HotkeyManager()
    private let snipController = SnipController()
    private let pinController = PinController()
    private let settingsStore = SettingsStore()
    private var settings = Settings.standard
    private var settingsWindowController: SettingsWindowController?
    private var menuRevealID = UUID()
    private var terminationTask: Task<Void, Never>?
    private lazy var hotCornerMonitor = HotCornerMonitor(
        isBusy: { [weak self] in self?.snipController.isActive ?? true },
        onTrigger: { [weak self] in
            guard let self, !self.snipController.isActive else { return }
            print("[hotcorner] triggered")
            self.snipController.start()
        }
    )
    private lazy var commandRouter = AppCommandRouter(
        snipController: snipController,
        pinController: pinController
    )

    /// CLI 通过 `iine://` 唤起；app 未运行时系统先启动进程再投递到这里。
    func application(_ application: NSApplication, open urls: [URL]) {
        menuRevealID = UUID()
        statusItemController?.dismissMenu()
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                for url in urls { self?.commandRouter.handle(url) }
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.editingMenu()
        // 设置里开着 UI 元素检测但还没授权时，启动就请求一次；
        // 不请求的话「辅助功能」列表里根本没有本应用，用户无从勾选。
        if settingsStore.load().detectUIElements, !UIElementDetector.isTrusted {
            _ = UIElementDetector.requestTrust()
        }
        print("[ax] trusted=\(UIElementDetector.isTrusted) detectUI=\(settingsStore.load().detectUIElements)")
        statusItemController = StatusItemController(
            onSnip: snipController.start,
            onPin: { [pinController] in pinController.pinFromPasteboard() },
            onTogglePassthrough: { [pinController] in pinController.togglePassthrough() },
            historyItems: { [snipController] in
                CaptureHistoryMenu.items(from: snipController.historySnapshot)
            },
            onReplayHistory: { [snipController] index in
                snipController.startReplayingHistory(at: index)
            },
            onClearHistory: { [snipController] in
                snipController.clearHistory()
            },
            pinGroupState: { [pinController] in Self.menuState(from: pinController) },
            onSelectPinGroup: { [pinController] id in pinController.activateGroup(id) },
            onCreatePinGroup: { [pinController] name in pinController.addGroup(named: name) },
            onRenamePinGroup: { [pinController] id, name in pinController.renameGroup(id, to: name) },
            onDeletePinGroup: { [pinController] id in pinController.deleteGroup(id) },
            onToggleSolo: { [pinController] in pinController.toggleSoloForCurrentPin() },
            onSelectAllPins: { [pinController] in pinController.selectAllPins() },
            onClearPinSelection: { [pinController] in pinController.clearSelection() },
            onJoinSelectionToGroup: { [pinController] in pinController.joinSelectionToActiveGroup() },
            onOpenSettings: { [weak self] in self?.showSettings() },
            onActiveWindow: { [snipController] in snipController.startActiveWindow() },
            onRepeatLastRegion: { [snipController] in snipController.repeatLastRegion() },
            onDelaySnip: { [snipController] in snipController.startDelayed(seconds: $0) },
            onCancelDelay: { [snipController] in snipController.cancelDelay() },
            delayRemaining: { [snipController] in snipController.delayRemainingSeconds }
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipEscape(_:)), name: .snipEscapePressed, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipCommitted(_:)), name: .snipCommitted, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipCopy(_:)), name: .snipCopyRequested, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipShare(_:)), name: .snipShareRequested, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipSave(_:)), name: .snipSaveRequested, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipTextRecognize(_:)), name: .snipTextRecognizeRequested, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipTranslate(_:)), name: .snipTranslateRequested, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipBarcodeScan(_:)), name: .snipBarcodeScanRequested, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipPin(_:)), name: .snipPinRequested, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipScrollRequested(_:)), name: .snipScrollRequested, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipScrollFinish(_:)), name: .snipScrollFinishRequested, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSnipScrollCancel(_:)), name: .snipScrollCancelRequested, object: nil)
        snipController.onPinImage = { [pinController] image, topLeft in
            pinController.pin(image: image, at: topLeft)
        }
        pinController.onRecognize = { [snipController] image, scale, translate, parent in
            snipController.presentRecognition(
                image: image, scale: scale,
                mode: translate ? .translation : .text,
                target: (parent as? PinWindow)?.translationTarget ?? .auto, parent: parent
            )
        }
        snipController.onOpenSettings = { [weak self] parent in
            self?.showSettings(relativeTo: parent)
        }
        print("\(AppInfo.displayName) launched")
        settings = settingsStore.load()
        applyRuntimeSettings()
        registerHotkeys()
        registerFixedHotkeys()
        // 工具条图标在启动后预热：第一次呼出截图不必等这 30 多个图标栅格化。
        DispatchQueue.main.async { ToolbarGlyph.preload() }
    }

    /// 菜单栏图标可能被系统折叠进「更多」，或者干脆没在可见区域。
    /// 再次打开应用（Finder / Spotlight / open -a）时把菜单弹出来，保证永远进得去。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let request = UUID()
        menuRevealID = request
        statusItemController?.dismissMenu()
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.menuRevealID == request, !self.snipController.isActive else { return }
                self.statusItemController?.revealMenu()
            }
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard terminationTask == nil else { return .terminateLater }
        menuRevealID = UUID()
        statusItemController?.dismissMenu()
        hotkeyManager.unregisterAll()
        functionKeyMonitor.unregisterAll()
        fixedHotkeyManager.unregisterAll()
        snipController.cancelDelay()
        snipController.cancel()
        terminationTask = Task { [snipController] in
            await snipController.waitForHistoryPersistence()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // 菜单栏应用未加载 MainMenu.xib，原生文本框的标准快捷键需要编辑菜单分派。
    static func editingMenu() -> NSMenu {
        let main = NSMenu()
        main.addItem(withTitle: AppInfo.displayName, action: nil, keyEquivalent: "").submenu = NSMenu()
        let edit = NSMenu(title: "编辑")
        main.addItem(withTitle: edit.title, action: nil, keyEquivalent: "").submenu = edit
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        return main
    }

    private func showSettings(relativeTo parent: NSWindow? = nil) {
        if settingsWindowController == nil {
            let controller = SettingsWindowController(
                store: settingsStore,
                settings: settings,
                onChange: { [weak self] updated in self?.applySettings(updated) }
            )
            controller.onRecordingStateChange = { [weak self] recording in
                guard let self else { return }
                if recording {
                    self.hotkeyManager.unregisterAll()
                    self.functionKeyMonitor.unregisterAll()
                    self.fixedHotkeyManager.unregisterAll()
                } else {
                    self.registerHotkeys()
                    self.registerFixedHotkeys()
                }
            }
            settingsWindowController = controller
        }
        settingsWindowController?.show(relativeTo: parent)
        // 重新注册一次，把启动时和本次打开之间的占用状态画到对应行。
        registerHotkeys()
    }

    private func applySettings(_ updated: Settings) {
        settings = updated
        applyRuntimeSettings()
        registerHotkeys()
    }

    private func applyRuntimeSettings() {
        snipController.quickSaveDirectory = settings.quickSaveDirectory
            .map { URL(fileURLWithPath: $0) }
        pinController.setRestoreCapacity(settings.restoreCapacity)
        hotCornerMonitor.apply(settings.hotCorners)
    }

    private func registerHotkeys() {
        hotkeyManager.unregisterAll()
        functionKeyMonitor.unregisterAll()
        var failures = Set<HotkeyAction>()
        for binding in settings.hotkeyBindings {
            let handler = Self.handler(for: binding.action, snip: snipController, pin: pinController)
            let hotkey = binding.hotkey
            let registered: Bool
            if FunctionKeyMonitor.requiresEventTap(
                keyCode: hotkey.keyCode,
                modifiers: hotkey.modifiers
            ) {
                // 亮度键 Carbon 收不到事件，改走键盘层监听。
                registered = functionKeyMonitor.register(keyCode: hotkey.keyCode, handler: handler)
            } else {
                registered = hotkeyManager.register(hotkey, handler: handler)
            }
            if !registered {
                failures.insert(binding.action)
            }
        }
        let summary = settings.hotkeyBindings
            .map { "\($0.action.rawValue)=\($0.hotkey.displayName)" }
            .joined(separator: ", ")
        print("[hotkey] registered \(summary) failures=\(failures.map(\.rawValue).sorted())")
        settingsWindowController?.showRegistrationFailures(failures)
    }

    /// 固定快捷键不走设置项，单独一个注册器，避免设置保存时被整批重注册牵连。
    private func registerFixedHotkeys() {
        fixedHotkeyManager.unregisterAll()
        let activeWindow = fixedHotkeyManager.register(.ctrlShiftW) { [snipController] in
            MainActor.assumeIsolated { snipController.startActiveWindow() }
        }
        let repeatRegion = fixedHotkeyManager.register(.ctrlShiftR) { [snipController] in
            MainActor.assumeIsolated { snipController.repeatLastRegion() }
        }
        print("[hotkey] fixed activeWindow=\(activeWindow) repeatRegion=\(repeatRegion)")
    }

    private static func handler(
        for action: HotkeyAction,
        snip: SnipController,
        pin: PinController
    ) -> () -> Void {
        switch action {
        case .snip:
            return {
                MainActor.assumeIsolated {
                    print("[hotkey] snip triggered")
                    let t0 = CFAbsoluteTimeGetCurrent()
                    snip.start()
                    let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                    print(String(format: "[perf] hotkey→overlay: %.1f ms", elapsed))
                }
            }
        case .pin:
            return { MainActor.assumeIsolated { _ = pin.pinFromPasteboard() } }
        case .togglePins:
            return { MainActor.assumeIsolated { _ = pin.toggleVisibility() } }
        case .passthrough:
            return { MainActor.assumeIsolated { _ = pin.togglePassthrough() } }
        }
    }

    @objc private func handleSnipEscape(_ notification: Notification) {
        snipController.cancel()
    }

    @objc private func handleSnipCommitted(_ notification: Notification) {
        snipController.commitSelection(notification)
    }

    @objc private func handleSnipCopy(_ notification: Notification) {
        snipController.copyPendingImage(notification)
    }

    @objc private func handleSnipShare(_ notification: Notification) {
        snipController.sharePendingImage(notification)
    }

    @objc private func handleSnipSave(_ notification: Notification) {
        snipController.savePendingImage(notification)
    }

    @objc private func handleSnipTextRecognize(_ notification: Notification) {
        snipController.recognizeTextPending(notification)
    }

    @objc private func handleSnipTranslate(_ notification: Notification) {
        snipController.translatePendingImage(notification)
    }

    @objc private func handleSnipBarcodeScan(_ notification: Notification) {
        snipController.scanBarcodePending(notification)
    }

    @objc private func handleSnipPin(_ notification: Notification) {
        snipController.pinPendingImage(notification)
    }

    @objc private func handleSnipScrollRequested(_ note: Notification) {
        snipController.handleScrollRequested(note)
    }

    @objc private func handleSnipScrollFinish(_ note: Notification) {
        snipController.handleScrollFinishRequested(note)
    }

    @objc private func handleSnipScrollCancel(_ note: Notification) {
        snipController.handleScrollCancelRequested(note)
    }

    private static func menuState(from controller: PinController) -> PinGroupMenuState {
        PinGroupMenuState(
            groups: controller.pinGroups.map {
                PinGroupMenuState.Group(id: $0.id, name: $0.name, isDefault: $0.isDefault)
            },
            activeID: controller.activePinGroupID,
            soloActive: controller.soloPinID != nil,
            selectedCount: controller.selectedPinCount,
            visibleCount: controller.visiblePinCount
        )
    }
}
