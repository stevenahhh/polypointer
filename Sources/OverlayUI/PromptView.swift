import AppKit

/// One column: who asks for what and why, which item, where, and how to answer.
final class PromptView: NSView {
    private static let margin: CGFloat = 20
    private static let detailsWidth: CGFloat = 240

    let content: PromptContent
    private let column = NSStackView()
    private let waiting = NSTextField(labelWithString: "")
    private let hint: NSTextField
    private let more = DetailsButton()
    private var buttons: [ClickOnlyButton] = []
    /// Left of the column, so no button moves when it opens.
    private var details: NSView?
    private var width: NSLayoutConstraint!
    var onResize: (@MainActor () -> Void)?

    private var styles: TextStyles { content.styles }
    private var small: NSFont { styles.font(.subheadline) }
    private var innerWidth: CGFloat { PromptContent.innerWidth * styles.unit }

    init(
        _ content: PromptContent, onDown: @escaping @MainActor (PromptChoice, InputFacts) -> Void,
        onUp: @escaping @MainActor (PromptChoice?, InputFacts) -> Void
    ) {
        self.content = content
        hint = .wrapping(
            content.hint, font: content.styles.font(.subheadline), color: .secondaryLabelColor,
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
        hint.textColor = state.isClickRefused ? .labelColor : .secondaryLabelColor
        waiting.stringValue = content.waiting(state.waiting)
        waiting.isHidden = state.waiting == 0
    }

    private func add(_ view: NSView, below gap: CGFloat) {
        if let last = column.arrangedSubviews.last { column.setCustomSpacing(gap * styles.unit, after: last) }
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
            label.textColor = .secondaryLabelColor
        }
        let icon = SymbolView(Self.appIcon(small))
        icon.contentTintColor = .secondaryLabelColor
        let space = NSView()
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [icon, name, space, waiting])
        header.spacing = 5 * styles.unit
        header.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        return header
    }

    /// Without an icon of its own the app is known by its symbol in the menu bar.
    private static func appIcon(_ font: NSFont) -> NSImage {
        if Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") != nil, let icon = NSApplication.shared.applicationIconImage?.copy() as? NSImage {
            icon.size = CGSize(width: 1.4 * font.pointSize, height: 1.4 * font.pointSize)
            return icon
        }
        return symbol("cursorarrow.motionlines", .init(pointSize: font.pointSize, weight: .regular)) ?? NSImage()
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

    private func addFacts() {
        let isOne = content.targets.count == 1
        for (index, target) in content.targets.enumerated() {
            if index == 1 { add(content.also, styles.font(.callout), below: 4) }
            let font = target.isQuote ? PromptContent.targetFont(styles, isOne: isOne) : styles.font(.body)
            add(target.label(font: font, width: innerWidth, maxLines: isOne ? 2 : 1), below: index == 0 ? 14 : 4)
        }
        if let nearby = content.nearby {
            add(nearby.label, small, .secondaryLabelColor, below: 8)
            if !nearby.lines.isEmpty { add(QuoteGround(nearby.lines, width: innerWidth, styles: styles), below: 4) }
        }
        if let place = content.place { add(place.label(font: styles.font(.callout), width: innerWidth), below: 8) }
        if !content.rows.isEmpty { add(grid(content.rows), below: 14) }
        if let lead = content.lead { add(lead, styles.font(.body, .semibold), below: 14) }
        for line in content.lines { add(line, styles.font(.callout), below: 4) }
        if let note = content.note { add(note, small, .secondaryLabelColor, below: 4) }
        if !content.details.isEmpty { addMore() }
    }

    private func grid(_ rows: [PromptContent.Row]) -> NSView {
        let names = rows.map { row in
            let name = NSTextField(labelWithString: row.label)
            name.font = styles.font(.body)
            name.textColor = .secondaryLabelColor
            return name
        }
        // A wrapping label has no width of its own, so the grid needs both column widths.
        let spacing = 12 * styles.unit, nameWidth = ceil(names.map(\.intrinsicContentSize.width).max() ?? 0)
        let valueWidth = innerWidth - spacing - nameWidth
        let values = rows.map { row in
            let value = NSTextField.bounded(
                row.value, font: row.isClaim ? styles.font(.body) : PromptContent.valueFont(styles),
                color: row.isClaim ? .secondaryLabelColor : .labelColor, width: valueWidth, maxLines: row.maxLines
            )
            value.setAccessibilityLabel("\(row.label): \(row.value)")
            return value
        }
        let grid = NSGridView(views: zip(names, values).map { [$0, $1] })
        grid.rowSpacing = 6 * styles.unit
        grid.columnSpacing = spacing
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).width = nameWidth
        grid.column(at: 1).width = valueWidth
        return grid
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
        more.title = content.more
        more.font = small
        more.target = self
        more.action = #selector(toggleDetails)
        more.setAccessibilityHelp(content.details.joined(separator: " "))
        more.point(left: true)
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
        more.point(left: details == nil)
        setFrameSize(fittingSize)
        needsDisplay = true
        onResize?()
    }
}

/// The details answer nothing, so any press opens them, also one by VoiceOver.
private final class DetailsButton: NSButton {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        contentTintColor = .secondaryLabelColor
        imagePosition = .imageLeading
        refusesFirstResponder = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// To the side on which the details open, or back.
    func point(left: Bool) {
        image = NSImage(systemSymbolName: left ? "chevron.left" : "chevron.right", accessibilityDescription: nil)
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
