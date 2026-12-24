import AppKit

/// The one page of the app: what it does, what it needs, what agents see and how to stop them.
final class StartPageView: NSView {
    struct Content: Equatable {
        let permissions: [PermissionCenter.Row]
        /// Nil while no shortcut works.
        var stopShortcut: String?
        var problem: AppProblem?

        var isReady: Bool { problem == nil && permissions.allSatisfy(\.isGranted) }
    }

    struct Actions {
        var request: @MainActor (Permission) -> Void = { _ in }
        var done: @MainActor () -> Void = {}
    }

    private static let innerWidth: CGFloat = 452
    private static let margin: CGFloat = 24
    private static let groupPadding: CGFloat = 12

    private let text: Localizer
    private let styles: TextStyles
    private var innerWidth: CGFloat { Self.innerWidth * styles.unit }

    init(_ content: Content, text: Localizer, styles: TextStyles = TextStyles(), actions: Actions = Actions()) {
        self.text = text
        self.styles = styles
        super.init(frame: .zero)
        let unit = styles.unit, column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        func add(_ view: NSView, below gap: CGFloat = 16) {
            if let last = column.arrangedSubviews.last { column.setCustomSpacing(styles.gap(gap), after: last) }
            column.addArrangedSubview(view)
        }
        add(header())
        if let problem = content.problem {
            let line = "\(problem.title). \(problem.detail)"
            add(marked("exclamationmark.triangle.fill", .systemOrange, paragraph(line, .labelColor, width: innerWidth - 22 * unit)))
        }
        add(GroupView(content.permissions.map { row($0, onRequest: actions.request) }, padding: Self.groupPadding * unit))
        if content.permissions.contains(where: { !$0.isGranted }) { add(paragraph(text(.pageHint), .quietLabelColor), below: 8) }
        add(section(text(.pageDataTitle), text(.pageData)))
        let stop = content.stopShortcut.map { text(.pageStop, $0, text(.menuStopAll)) } ?? text(.pageStopNoShortcut, text(.menuStopAll))
        add(section(text(.pageStopTitle), stop), below: 14)
        add(footer(isReady: content.isReady, onDone: actions.done), below: 18)
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        let margin = Self.margin * unit
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: innerWidth + 2 * margin),
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),
            column.topAnchor.constraint(equalTo: topAnchor, constant: 18 * unit),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18 * unit),
        ])
        setFrameSize(fittingSize)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    private func header() -> NSView {
        let size = 44 * styles.unit, icon = NSImageView(image: PromptView.appIcon(size: size))
        icon.widthAnchor.constraint(equalToConstant: size).isActive = true
        icon.heightAnchor.constraint(equalToConstant: size).isActive = true
        // The name beside it says the same.
        icon.setAccessibilityElement(false)
        let width = innerWidth - size - 12 * styles.unit
        let texts = stack([
            NSTextField.wrapping("Polypointer", font: styles.font(.title2, .semibold), color: .labelColor, width: width),
            paragraph(text(.pageWhat), .labelColor, width: width),
        ], spacing: 2)
        let line = NSStackView(views: [icon, texts])
        line.spacing = 12 * styles.unit
        return line
    }

    /// The state stands beside the name, so the reason has the whole width.
    private func row(_ row: PermissionCenter.Row, onRequest: @escaping @MainActor (Permission) -> Void) -> NSView {
        let width = innerWidth - 2 * Self.groupPadding * styles.unit, name = text(row.permission.name)
        let use: Message = switch row.permission {
        case .accessibility: .permissionAccessibilityUse
        case .screenRecording: .permissionScreenRecordingUse
        case .inputMonitoring: .permissionInputMonitoringUse
        }
        let title = NSTextField(labelWithString: name), space = NSView()
        title.font = styles.font(.body, .semibold)
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let state: NSView
        if row.isGranted {
            let word = NSTextField(labelWithString: text(.permissionGranted))
            word.font = styles.font(.body)
            state = marked("checkmark.circle.fill", .systemGreen, word)
        } else {
            let button = PageButton(text(.permissionRequest), styles) { onRequest(row.permission) }
            button.setAccessibilityLabel(text(.permissionRequestLabel, name))
            button.setAccessibilityHelp(text(.permissionMissing))
            state = button
        }
        let line = NSStackView(views: [title, space, state])
        line.widthAnchor.constraint(equalToConstant: width).isActive = true
        return stack([line, paragraph(text(use), .quietLabelColor, width: width)], spacing: 3)
    }

    private func footer(isReady: Bool, onDone: @escaping @MainActor () -> Void) -> NSView {
        let done = PageButton(text(.pageDone), styles, onPress: onDone), space = NSView()
        done.controlSize = .large
        done.keyEquivalent = "\r"
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let ready = NSTextField(labelWithString: text(.pageReady))
        ready.font = styles.font(.body, .semibold)
        let line = NSStackView(views: (isReady ? [marked("checkmark.circle.fill", .systemGreen, ready)] : []) + [space, done])
        line.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        return line
    }

    private func section(_ title: String, _ body: String) -> NSView {
        stack([NSTextField.wrapping(title, font: styles.font(.body, .semibold), color: .labelColor, width: innerWidth), paragraph(body, .labelColor)], spacing: 3)
    }

    private func paragraph(_ string: String, _ color: NSColor, width: CGFloat? = nil) -> NSTextField {
        let label = NSTextField.wrapping(string, font: styles.font(.callout), color: color, width: width ?? innerWidth)
        label.widthAnchor.constraint(equalToConstant: width ?? innerWidth).isActive = true
        return label
    }

    /// The words say the same as the symbol.
    private func marked(_ symbol: String, _ color: NSColor, _ words: NSTextField) -> NSView {
        let mark = NSImageView()
        mark.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: styles.font(.body).pointSize, weight: .regular))
        mark.contentTintColor = color
        mark.setAccessibilityElement(false)
        let line = NSStackView(views: [mark, words])
        line.alignment = .firstBaseline
        line.spacing = 5 * styles.unit
        return line
    }

    private func stack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = styles.gap(spacing)
        return stack
    }
}

/// Rows on a ground of their own, divided by lines, as in System Settings.
private final class GroupView: NSView {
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

    @objc private func pressed() { onPress() }
}

/// The window of the page. It reads the permissions again whenever the person comes back to it, because the system
/// does not announce changes.
@MainActor
final class StartPage: NSObject, NSWindowDelegate {
    private let center: PermissionCenter
    private let text: Localizer
    private let content: @MainActor () -> StartPageView.Content
    private var window: NSWindow?
    private var onClose: (@MainActor () -> Void)?

    init(center: PermissionCenter, text: Localizer, content: @escaping @MainActor () -> StartPageView.Content) {
        self.center = center
        self.text = text
        self.content = content
        super.init()
        center.onChange = { [weak self] in self?.reload() }
    }

    /// The person asked for it, so it may take the focus.
    func open(onClose: (@MainActor () -> Void)?) {
        let window = prepared(onClose: onClose)
        if !window.isVisible { window.center() }
        NSApplication.shared.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// The window with the page as it is now, not on the screen yet. `onClose` runs when the person closes it.
    func prepared(onClose: (@MainActor () -> Void)? = nil) -> NSWindow {
        self.onClose = onClose ?? self.onClose
        let window = window ?? makeWindow()
        self.window = window
        reload()
        return window
    }

    /// The app ends, which says nothing about the person.
    func close() {
        onClose = nil
        window?.close()
    }

    func windowDidBecomeKey(_ notification: Notification) { reload() }

    func windowWillClose(_ notification: Notification) {
        onClose?()
        onClose = nil
    }

    private func reload() {
        guard let window else { return }
        let room = (window.screen ?? NSScreen.main).map { $0.visibleFrame.height - (window.frame.height - window.contentLayoutRect.height) }
        let actions = StartPageView.Actions(
            request: { [weak self] permission in
                self?.center.request(permission)
                self?.reload()
            },
            done: { [weak self] in self?.window?.performClose(nil) }
        )
        let view = TextStyles.largest(within: room) { StartPageView(content(), text: text, styles: $0, actions: actions) }
        window.contentView = view
        window.setContentSize(view.fittingSize)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = "Polypointer"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        return window
    }
}
