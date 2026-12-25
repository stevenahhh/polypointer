import AppKit

/// One column: who asks for what and why, which item, where, and how to answer.
final class PromptView: NSView {
    private static let margin: CGFloat = 20
    private static let detailsWidth: CGFloat = 240

    let content: PromptContent
    private let isStrong: Bool
    private let column = NSStackView()
    private let waiting = NSTextField(labelWithString: "")
    private let hint: NSTextField
    private var more: Disclosure?
    private var buttons: [ClickOnlyButton] = []
    /// Left of the column, so no button moves when it opens.
    private var details: NSView?
    private var width: NSLayoutConstraint!
    var onResize: (@MainActor () -> Void)?

    private var styles: TextStyles { content.styles }
    private var small: NSFont { styles.font(.subheadline) }
    private var innerWidth: CGFloat { PromptContent.innerWidth * styles.unit }

    /// `isStrong` for Increase Contrast.
    init(
        _ content: PromptContent, isStrong: Bool = false, onDown: @escaping @MainActor (PromptChoice, InputFacts) -> Void,
        onUp: @escaping @MainActor (PromptChoice?, InputFacts) -> Void
    ) {
        self.content = content
        self.isStrong = isStrong
        hint = .wrapping(
            content.hint, font: content.styles.font(.subheadline), color: .quietLabelColor,
            width: PromptContent.innerWidth * content.styles.unit
        )
        super.init(frame: .zero)
        column.orientation = .vertical
        column.alignment = .leading
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        addHeading()
        addFacts()
        addAnswer(onDown: onDown, onUp: onUp)
        width = widthAnchor.constraint(equalToConstant: innerWidth + 2 * Self.margin)
        NSLayoutConstraint.activate([
            width,
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.margin),
            column.widthAnchor.constraint(equalToConstant: innerWidth),
            column.topAnchor.constraint(equalTo: topAnchor, constant: Self.margin - 4),
            column.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: 4 - Self.margin),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(content.title)
        setAccessibilityHelp(content.voiceOverHelp)
        update(PromptState())
        setFrameSize(fittingSize)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    func update(_ state: PromptState) {
        for button in buttons { button.isEnabled = state.isSettled }
        hint.stringValue = state.isClickRefused ? content.refusal : content.hint
        hint.textColor = state.isClickRefused ? .labelColor : .quietLabelColor
        waiting.stringValue = content.waiting(state.waiting)
        waiting.isHidden = state.waiting == 0
    }

    private func add(_ view: NSView, below gap: CGFloat) {
        if let last = column.arrangedSubviews.last { column.setCustomSpacing(styles.gap(gap), after: last) }
        column.addArrangedSubview(view)
    }

    private func add(_ text: String, _ font: NSFont, _ color: NSColor = .labelColor, below gap: CGFloat) {
        add(NSTextField.wrapping(text, font: font, color: color, width: innerWidth), below: gap)
    }

    private func addHeading() {
        let title = styles.font(.title3, .semibold), body = styles.font(.body)
        add(header(), below: 0)
        add(line(content.title, title, symbol: content.slot.map { CursorView.mark(slot: $0, font: title) }), below: 10)
        for reason in content.reasons { add(line(reason.text, body, symbol: reason.isCaution ? Self.caution(body) : nil), below: 4) }
    }

    private func header() -> NSView {
        let name = NSTextField(labelWithString: "Polypointer")
        for label in [name, waiting] {
            label.font = small
            label.textColor = .quietLabelColor
        }
        let icon = SymbolView(Self.appIcon(size: 1.4 * small.pointSize))
        icon.contentTintColor = .quietLabelColor
        let space = NSView()
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [icon, name, space, waiting])
        header.spacing = 5 * styles.unit
        header.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        return header
    }

    /// Without an icon of its own the app is known by its symbol in the menu bar.
    static func appIcon(size: CGFloat) -> NSImage {
        if Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") != nil, let icon = NSApplication.shared.applicationIconImage?.copy() as? NSImage {
            icon.size = CGSize(width: size, height: size)
            return icon
        }
        return symbol("cursorarrow.motionlines", .init(pointSize: size / 1.4, weight: .regular)) ?? NSImage()
    }

    /// A second configuration would replace the first one, so size and colors come together.
    private static func caution(_ font: NSFont) -> NSImage? {
        symbol("exclamationmark.triangle.fill", .init(pointSize: font.pointSize, weight: .regular).applying(.preferringMulticolor()))
    }

    private static func symbol(_ name: String, _ configuration: NSImage.SymbolConfiguration) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
    }

    /// In prompts about an agent symbols stand in a column of their own, so title and reasons begin at one edge.
    private func line(_ text: String, _ font: NSFont, symbol: NSImage?) -> NSView {
        guard content.slot != nil else { return NSTextField.wrapping(text, font: font, color: .labelColor, width: innerWidth) }
        let symbolWidth = 17 * styles.unit, gap = 5 * styles.unit
        let view = SymbolView(symbol ?? NSImage(size: CGSize(width: 1, height: 1)))
        view.widthAnchor.constraint(equalToConstant: symbolWidth).isActive = true
        let label = NSTextField.wrapping(text, font: font, color: .labelColor, width: innerWidth - symbolWidth - gap)
        let line = NSStackView(views: [view, label])
        line.alignment = .firstBaseline
        line.spacing = gap
        return line
    }

    /// Nothing that an app says stands anywhere but in the box.
    private func addFacts() {
        if let signer = content.signer { add(line(signer), below: 14) }
        if let box = content.box, !box.rows.isEmpty { add(AppBoxView(box, styles: styles, isStrong: isStrong), below: 12) }
        if let note = content.note { add(note, small, .quietLabelColor, below: 6) }
        // Darker than the others, which people know after a while.
        if let leftOut = content.leftOut { add(leftOut, small, below: 6) }
        if !content.gaps.isEmpty { add(content.gaps.joined(separator: " "), small, .quietLabelColor, below: 6) }
        if let lead = content.lead { add(lead, styles.font(.body, .semibold), below: 14) }
        for line in content.lines { add(line, styles.font(.callout), below: 4) }
        if !content.details.isEmpty { addMore() }
    }

    private func line(_ signer: PromptContent.Signer) -> NSView {
        let label = NSTextField(labelWithString: signer.label), value = NSTextField(labelWithString: signer.value)
        (label.font, label.textColor) = (styles.font(.body), .quietLabelColor)
        (value.font, value.textColor) = (styles.font(.body, .medium), .labelColor)
        let line = NSStackView(views: [label, value])
        line.alignment = .firstBaseline
        line.spacing = 10 * styles.unit
        return line
    }

    private func addAnswer(
        onDown: @escaping @MainActor (PromptChoice, InputFacts) -> Void, onUp: @escaping @MainActor (PromptChoice?, InputFacts) -> Void
    ) {
        // The refusal takes the place of the hint, and no button may move then.
        let refusal = NSTextField.wrapping(content.refusal, font: small, color: .labelColor, width: innerWidth)
        hint.heightAnchor.constraint(equalToConstant: max(hint.fittingSize.height, refusal.fittingSize.height)).isActive = true
        add(hint, below: 14)
        buttons = [(PromptChoice.deny, content.deny), (.approve, content.approve)].map { choice, title in
            let button = ClickOnlyButton(
                title: title, help: content.buttonHelp, onDown: { onDown(choice, $0) },
                onUp: { inside, input in onUp(inside ? choice : nil, input) }
            )
            button.identifier = PromptPart.button(choice)
            button.font = styles.font(.body)
            if #available(macOS 26, *), styles.unit > 1.15 { button.controlSize = .extraLarge }
            return button
        }
        let row = NSStackView(views: buttons)
        row.distribution = .fillEqually
        row.spacing = 12 * styles.unit
        row.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        add(row, below: 10)
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        NSColor.windowBackgroundColor.setFill()
        shape.fill()
        NSColor.separatorColor.setStroke()
        shape.stroke()
        guard let details else { return }
        NSColor.separatorColor.setFill()
        CGRect(x: details.frame.maxX + Self.margin / 2, y: Self.margin, width: 1, height: bounds.height - 2 * Self.margin).fill()
    }
}

/// What few people need to read before they answer.
extension PromptView {
    private func addMore() {
        let help = content.details.joined(separator: " ")
        let more = Disclosure(content.more, help: help, font: small, target: self, action: #selector(toggleDetails))
        self.more = more
        add(more, below: 8)
    }

    @objc func toggleDetails() {
        let extra = Self.detailsWidth * styles.unit
        if let details {
            details.removeFromSuperview()
            self.details = nil
            width.constant -= extra + Self.margin
        } else {
            let texts = [(content.more, styles.font(.subheadline, .semibold))] + content.details.map { ($0, small) }
            let stack = NSStackView(views: texts.map { NSTextField.wrapping($0, font: $1, color: .labelColor, width: extra) })
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8 * styles.unit
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack, positioned: .below, relativeTo: nil)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.margin),
                stack.widthAnchor.constraint(equalToConstant: extra),
                stack.topAnchor.constraint(equalTo: column.topAnchor),
                stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -Self.margin),
            ])
            details = stack
            width.constant += extra + Self.margin
        }
        more?.isOpen = details != nil
        setFrameSize(fittingSize)
        needsDisplay = true
        onResize?()
    }
}

/// Says nothing that the text beside it does not say, and moves the prompt like that text.
private final class SymbolView: NSImageView {
    convenience init(_ image: NSImage) {
        self.init(image: image)
        setAccessibilityElement(false)
    }

    override var mouseDownCanMoveWindow: Bool { true }
}
