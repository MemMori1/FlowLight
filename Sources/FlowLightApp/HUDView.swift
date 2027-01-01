import AppKit

/// 半透明 HUD 浮层（详细设计 §13）。
final class HUDView: NSView {
    private let label = NSTextField(wrappingLabelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0, alpha: 0.55).cgColor
        layer?.cornerRadius = 8
        label.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        label.textColor = .white
        label.drawsBackground = false
        label.isEditable = false
        label.isSelectable = false
        label.frame = bounds.insetBy(dx: 10, dy: 8)
        label.autoresizingMask = [.width, .height]
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func update(_ text: String) { label.stringValue = text }
}
