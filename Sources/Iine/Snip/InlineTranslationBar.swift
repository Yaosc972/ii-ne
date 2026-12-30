import AppKit
import IineCore

@MainActor
final class InlineTranslationBar: NSView {
    let mode = AppModeControl(labels: ["原文", "译文"], target: nil, action: nil)
    private let status = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let copyButton = AppActionButton(title: "复制译文", emphasis: .quiet, target: nil, action: nil)
    private let retryButton = AppActionButton(title: "重试", emphasis: .quiet, target: nil, action: nil)
    private let closeButton = HoverButton()
    var onClose: (() -> Void)?
    var onRetry: (() -> Void)?
    var onToggle: (() -> Void)?
    var onCopy: (() -> Void)?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 312, height: 40))
        appearance = NSAppearance(named: .aqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.borderColor = NSColor(white: 0, alpha: 0.12).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 14
        mode.setAccessibilityLabel("原文与译文对照")
        mode.target = self
        mode.action = #selector(toggle)
        mode.frame = NSRect(x: 5, y: 4, width: 128, height: 32)
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.lineBreakMode = .byTruncatingTail
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.frame = NSRect(x: 13, y: 12, width: 16, height: 16)
        copyButton.target = self
        copyButton.action = #selector(copyText)
        retryButton.target = self
        retryButton.action = #selector(retry)
        closeButton.isBordered = false
        closeButton.title = ""
        closeButton.image = ToolbarGlyph.image(.close)
        closeButton.hoverTitle = "退出翻译 · Esc"
        closeButton.setAccessibilityLabel("退出翻译")
        closeButton.target = self
        closeButton.action = #selector(closeTranslation)
        for control in [mode, copyButton, retryButton, closeButton] as [NSControl] {
            control.refusesFirstResponder = true
            addSubview(control)
        }
        addSubview(status)
        addSubview(spinner)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }
    override func mouseDown(with event: NSEvent) {}

    func showProgress(_ message: String) {
        configure(width: 220, message: message)
        spinner.startAnimation(nil)
        status.frame = NSRect(x: 38, y: 11, width: 140, height: 18)
    }

    func showFailure(_ message: String, maxWidth: CGFloat) {
        let width = min(maxWidth, max(236, ceil((message as NSString).size(withAttributes: [.font: status.font!]).width) + 118))
        configure(width: width, message: message)
        status.frame = NSRect(x: 14, y: 11, width: width - 111, height: 18)
        status.textColor = AppPalette.color(.error)
        status.toolTip = message
        retryButton.frame = NSRect(x: width - 93, y: 4, width: 54, height: 32)
        retryButton.isHidden = false
    }

    func showResult(language: String, translated: Bool) {
        configure(width: 320, message: language)
        mode.isHidden = false
        mode.selectedSegment = translated ? 1 : 0
        status.frame = NSRect(x: 143, y: 11, width: 54, height: 18)
        copyButton.frame = NSRect(x: 198, y: 4, width: 82, height: 32)
        copyButton.isHidden = false
    }

    private func configure(width: CGFloat, message: String) {
        setFrameSize(NSSize(width: width, height: 40))
        mode.isHidden = true
        copyButton.isHidden = true
        retryButton.isHidden = true
        spinner.stopAnimation(nil)
        status.stringValue = message
        status.toolTip = nil
        status.textColor = AppPalette.color(.secondaryText)
        closeButton.frame = NSRect(x: width - 37, y: 4, width: 32, height: 32)
        isHidden = false
    }

    @objc private func closeTranslation() { onClose?() }
    @objc private func retry() { onRetry?() }
    @objc private func toggle() { onToggle?() }
    @objc private func copyText() { onCopy?() }
}
