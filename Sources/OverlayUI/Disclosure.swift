import AppKit

/// The disclosure triangle of the system and its words, which can be pressed as well. It points to the right
/// when closed and down when open. It answers nothing, so any press counts, also one by VoiceOver.
final class Disclosure: NSStackView {
    private let triangle = PressButton()
    private let words = PressButton()

    var isOpen: Bool {
        get { triangle.state == .on }
        set { triangle.state = newValue ? .on : .off }
    }

    init(_ title: String, help: String, font: NSFont, target: AnyObject, action: Selector) {
        super.init(frame: .zero)
        spacing = 4
        triangle.setButtonType(.pushOnPushOff)
        triangle.bezelStyle = .disclosure
        triangle.title = ""
        triangle.setAccessibilityLabel(title)
        triangle.setAccessibilityHelp(help)
        words.title = title
        words.font = font
        words.isBordered = false
        words.contentTintColor = .secondaryLabelColor
        // VoiceOver finds the triangle, which says the same words.
        words.cell?.setAccessibilityElement(false)
        for button in [triangle, words] {
            button.refusesFirstResponder = true
            button.target = target
            button.action = action
            addArrangedSubview(button)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }
}

/// The panel is never key, so every press is a first click.
private final class PressButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
