import AppKit

final class PromptView: NSView {
    static let width: CGFloat = 400
    static let valueFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    private static let margin: CGFloat = 20
    private static let columnSpacing: CGFloat = 12
    private static var innerWidth: CGFloat { width - 2 * margin }

    init(
        _ content: PromptContent, onDown: @escaping @MainActor (PromptChoice, InputFacts) -> Void,
        onUp: @escaping @MainActor (PromptChoice?, InputFacts) -> Void
    ) {
        super.init(frame: .zero)
        let title = NSTextField.wrapping(
            content.title, font: .systemFont(ofSize: 15, weight: .semibold), color: .labelColor, width: Self.innerWidth
        )
        let stack = NSStackView(views: [title])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        if let reason = content.repeatReason {
            stack.addArrangedSubview(NSTextField.wrapping(
                reason, font: .systemFont(ofSize: 12), color: .labelColor, width: Self.innerWidth
            ))
            stack.setCustomSpacing(4, after: title)
        }
        if !content.rows.isEmpty { stack.addArrangedSubview(Self.grid(content.rows)) }
        let notes = NSStackView(views: content.notes.map {
            NSTextField.wrapping($0, font: .systemFont(ofSize: 12), color: .secondaryLabelColor, width: Self.innerWidth)
        })
        notes.orientation = .vertical
        notes.alignment = .leading
        notes.spacing = 5
        stack.addArrangedSubview(notes)
        stack.addArrangedSubview(NSTextField.wrapping(
            content.hardwareOnly, font: .systemFont(ofSize: 12), color: .labelColor, width: Self.innerWidth
        ))

        func button(_ choice: PromptChoice, _ title: String) -> ClickOnlyButton {
            ClickOnlyButton(
                title: title, help: content.voiceOverHelp, onDown: { onDown(choice, $0) },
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
            let value = NSTextField.bounded(
                row.value, font: row.isClaim ? .systemFont(ofSize: valueFont.pointSize) : valueFont,
                color: row.isClaim ? .secondaryLabelColor : .labelColor, width: valueWidth, maxLines: row.maxLines
            )
            value.setAccessibilityLabel("\(row.label): \(row.value)")
            return value
        }
        // Added in the order in which they are seen, so that the accessibility tree has it too.
        var cells: [[NSView]] = []
        var wide: [Int] = []
        for (index, row) in rows.enumerated() {
            cells.append([names[index], values[index]])
            guard let nearby = row.nearby else { continue }
            wide.append(cells.count)
            cells.append([nearby.view(width: innerWidth), NSGridCell.emptyContentView])
        }
        let grid = NSGridView(views: cells)
        for index in wide { grid.row(at: index).mergeCells(in: NSRange(location: 0, length: 2)) }
        grid.rowSpacing = 6
        grid.columnSpacing = columnSpacing
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).width = nameWidth
        grid.column(at: 1).width = valueWidth
        return grid
    }
}
