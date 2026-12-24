import AppKit

/// A standard button that reacts to mouse events only. It has no action or key equivalent,
/// so a key or an accessibility press never reaches the prompt.
final class ClickOnlyButton: NSButton {
    private let onDown: @MainActor (InputFacts) -> Void
    private let onUp: @MainActor (_ inside: Bool, InputFacts) -> Void

    init(
        title: String, help: String, onDown: @escaping @MainActor (InputFacts) -> Void,
        onUp: @escaping @MainActor (_ inside: Bool, InputFacts) -> Void
    ) {
        self.onDown = onDown
        self.onUp = onUp
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .push
        controlSize = .large
        refusesFirstResponder = true
        setAccessibilityLabel(title)
        setAccessibilityHelp(help)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    /// The panel is never key, so every click is a first click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { false }
    override func performClick(_ sender: Any?) {}

    override func mouseDown(with event: NSEvent) {
        highlight(true)
        onDown(InputFacts(event))
    }

    override func mouseDragged(with event: NSEvent) { highlight(contains(event)) }

    override func mouseUp(with event: NSEvent) {
        highlight(false)
        onUp(contains(event), InputFacts(event))
    }

    private func contains(_ event: NSEvent) -> Bool { bounds.contains(convert(event.locationInWindow, from: nil)) }
}

final class PromptView: NSView {
    static let width: CGFloat = 400
    private static let margin: CGFloat = 20
    private static let columnSpacing: CGFloat = 12
    private static var innerWidth: CGFloat { width - 2 * margin }

    init(
        _ content: PromptContent, onDown: @escaping @MainActor (PromptChoice, InputFacts) -> Void,
        onUp: @escaping @MainActor (PromptChoice?, InputFacts) -> Void
    ) {
        super.init(frame: .zero)
        let title = Self.label(content.title, font: .systemFont(ofSize: 15, weight: .semibold), color: .labelColor)
        let stack = NSStackView(views: [title])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        if !content.rows.isEmpty { stack.addArrangedSubview(Self.grid(content.rows)) }
        for note in content.notes {
            stack.addArrangedSubview(Self.label(note, font: .systemFont(ofSize: 12), color: .secondaryLabelColor))
        }
        stack.addArrangedSubview(Self.label(content.hardwareOnly, font: .systemFont(ofSize: 12), color: .labelColor))

        func button(_ choice: PromptChoice, _ title: String) -> ClickOnlyButton {
            ClickOnlyButton(
                title: title, help: content.hardwareOnly, onDown: { onDown(choice, $0) },
                onUp: { inside, input in onUp(inside ? choice : nil, input) }
            )
        }
        let buttons = NSStackView(views: [button(.deny, content.deny), button(.approve, content.approve)])
        buttons.distribution = .fillEqually
        buttons.spacing = 10
        stack.addArrangedSubview(buttons)

        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.margin),
            stack.widthAnchor.constraint(equalToConstant: Self.innerWidth),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Self.margin),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.margin),
            buttons.widthAnchor.constraint(equalToConstant: Self.innerWidth),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(content.title)
        setAccessibilityHelp(content.hardwareOnly)
        setFrameSize(fittingSize)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        NSColor.windowBackgroundColor.setFill()
        shape.fill()
        NSColor.separatorColor.setStroke()
        shape.stroke()
    }

    private static func grid(_ rows: [PromptContent.Row]) -> NSView {
        let names = rows.map { row in
            let name = NSTextField(labelWithString: row.label)
            name.font = .systemFont(ofSize: 13)
            name.textColor = .secondaryLabelColor
            return name
        }
        // A wrapping label has no width of its own, so the grid needs both column widths.
        let nameWidth = ceil(names.map(\.intrinsicContentSize.width).max() ?? 0)
        let valueWidth = innerWidth - columnSpacing - nameWidth
        let values = rows.map { row in
            let value = label(row.value, font: .systemFont(ofSize: 13, weight: .medium), color: .labelColor, width: valueWidth)
            value.setAccessibilityLabel("\(row.label): \(row.value)")
            return value
        }
        let grid = NSGridView(views: zip(names, values).map { [$0, $1] })
        grid.rowSpacing = 6
        grid.columnSpacing = columnSpacing
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).width = nameWidth
        grid.column(at: 1).width = valueWidth
        return grid
    }

    /// Wraps instead of truncating: `UntrustedText` already limits the length, and a hidden end
    /// could change the meaning.
    private static func label(_ text: String, font: NSFont, color: NSColor, width: CGFloat = innerWidth) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.textColor = color
        label.isSelectable = false
        label.lineBreakStrategy = .hangulWordPriority
        label.preferredMaxLayoutWidth = width
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }
}

/// Shows prompts above other windows without taking key focus or activating the app.
final class PromptPanel: PromptSurface {
    let panel = OverlayPanel(level: NSWindow.Level(NSWindow.Level.statusBar.rawValue + 1), clickThrough: false)
    private let names: SeatNames
    weak var center: PromptCenter?

    init(names: SeatNames) {
        self.names = names
        panel.hasShadow = true
    }

    func show(_ subject: PromptSubject, id: UInt64) {
        let content = PromptContent(subject, names: names)
        panel.contentView = PromptView(
            content,
            onDown: { [weak self] in self?.center?.mouseDown($0, prompt: id, input: $1) },
            onUp: { [weak self] in self?.center?.mouseUp($0, prompt: id, input: $1) }
        )
        reposition()
        panel.orderFrontRegardless()
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: "\(content.title) \(content.hardwareOnly)", .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    func hide() {
        panel.orderOut(nil)
        panel.contentView = nil
    }

    func reposition() {
        guard let view = panel.contentView else { return }
        let displays = Displays.current()
        let active = NSScreen.main?.displayID
        guard let display = displays.first(where: { $0.id == active }) ?? displays.first else { return }
        panel.move(to: PromptContent.frame(size: view.fittingSize, on: display))
    }
}
