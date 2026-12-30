import CoreGraphics
import Foundation

/// F1、F2 是 WindowServer 独占的亮度键，Carbon 热键注册成功也收不到事件。
/// 用 CGEventTap 在键盘层直接监听，只把登记的 keyCode 交给调用方。
public final class FunctionKeyMonitor {
    public typealias Handler = () -> Void

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var handlers: [UInt32: Handler] = [:]
    private var consumedKeys: Set<UInt32> = []

    public init() {}

    deinit { unregisterAll() }

    /// 亮度和静音这类独佔键的 keyCode，Carbon 收不到，需要走事件监听。
    public static func requiresEventTap(keyCode: UInt32, modifiers: UInt32) -> Bool {
        guard modifiers == 0 else { return false }
        return keyCode == 122 || keyCode == 120 || keyCode == 107
    }

    @discardableResult
    public func register(keyCode: UInt32, handler: @escaping Handler) -> Bool {
        handlers[keyCode] = handler
        return ensureTap()
    }

    public func unregisterAll() {
        handlers.removeAll()
        consumedKeys.removeAll()
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        self.tap = nil
        self.source = nil
    }

    static func accepts(_ event: CGEvent, type: CGEventType) -> Bool {
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        return type == .keyDown && event.flags.intersection(modifiers).isEmpty
            && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
    }

    private func consume(_ event: CGEvent, type: CGEventType) -> Bool {
        let code = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp { return consumedKeys.remove(code) != nil }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
            return consumedKeys.contains(code)
        }
        guard Self.accepts(event, type: type), handlers[code] != nil else {
            consumedKeys.remove(code)
            return false
        }
        consumedKeys.insert(code)
        // 先结束事件回调，再抓取多屏，避免耗时操作导致系统停用监听。
        DispatchQueue.main.async { [weak self] in self?.handlers[code]?() }
        return true
    }

    private func ensureTap() -> Bool {
        if tap != nil { return true }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        // 已有辅助功能授权时拦截匹配的按键，避免前台应用同时响应 F1。
        let options: CGEventTapOptions = UIElementDetector.isTrusted ? .defaultTap : .listenOnly
        guard let created = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: options,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<FunctionKeyMonitor>
                    .fromOpaque(refcon).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    monitor.consumedKeys.removeAll()
                    if let tap = monitor.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                    return Unmanaged.passUnretained(event)
                }
                if monitor.consume(event, type: type) { return nil }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }
        tap = created
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: created, enable: true)
        return true
    }
}
