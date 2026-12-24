import AppKit

/// What the windows of the app are made of.
extension TextStyles {
    @MainActor
    func paragraph(_ string: String, _ color: NSColor = .labelColor, width: CGFloat) -> NSTextField {
        let label = NSTextField.wrapping(string, font: font(.callout), color: color, width: width)
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        return label
    }

    /// The words say the same as the symbol.
    @MainActor
    func marked(_ symbol: String, _ color: NSColor, _ words: NSTextField) -> NSView {
        let mark = NSImageView()
        mark.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: font(.body).pointSize, weight: .regular))
        mark.contentTintColor = color
        mark.setAccessibilityElement(false)
        let line = NSStackView(views: [mark, words])
        line.alignment = .firstBaseline
        line.spacing = 5 * unit
        return line
    }

    @MainActor
    func stack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = gap(spacing)
        return stack
    }
}

/// Rows on a ground of their own, divided by lines, as in System Settings.
final class GroupView: NSView {
    private let rows: [NSView]
    private let padding: CGFloat

    init(_ rows: [NSView], padding: CGFloat) {
        (self.rows, self.padding) = (rows, padding)
        super.init(frame: .zero)
        let column = NSStackView(views: rows)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 1.5 * padding
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
            column.topAnchor.constraint(equalTo: topAnchor, constant: 0.75 * padding),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -0.75 * padding),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        NSColor.quaternarySystemFill.setFill()
        shape.fill()
        NSColor.separatorColor.setStroke()
        shape.stroke()
        NSColor.separatorColor.setFill()
        for row in rows.dropLast() {
            let bottom = convert(row.bounds, from: row).minY - 0.75 * padding
            CGRect(x: padding, y: bottom, width: bounds.width - 2 * padding, height: 1).fill(using: .sourceOver)
        }
    }
}

final class PageButton: NSButton {
    private let onPress: @MainActor () -> Void

    init(_ title: String, _ styles: TextStyles, onPress: @escaping @MainActor () -> Void) {
        self.onPress = onPress
        super.init(frame: .zero)
        self.title = title
        font = styles.font(.body)
        bezelStyle = .push
        target = self
        action = #selector(pressed)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    /// The one that Return presses.
    static func done(_ text: Localizer, _ styles: TextStyles, onPress: @escaping @MainActor () -> Void) -> PageButton {
        let button = PageButton(text(.pageDone), styles, onPress: onPress)
        button.controlSize = .large
        button.keyEquivalent = "\r"
        return button
    }

    @objc private func pressed() { onPress() }
}

extension NSWindow {
    /// Without a size yet. It is never a tab, because the person looks for it by its title.
    static func page(_ title: String) -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = title
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        return window
    }

    /// A content view takes the size of its window at once, so the size that the page needs has to be asked for.
    func setPage(_ view: NSView) {
        contentView = view
        setContentSize(view.fittingSize)
    }

    /// The person asked for it, so it may take the focus.
    func openAsPage() {
        if !isVisible { center() }
        NSApplication.shared.activate()
        makeKeyAndOrderFront(nil)
    }
}
