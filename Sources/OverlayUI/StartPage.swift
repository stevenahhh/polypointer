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
        var connect: @MainActor () -> Void = {}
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
            add(styles.marked("exclamationmark.triangle.fill", .systemOrange, styles.paragraph(line, width: innerWidth - 22 * unit)))
        }
        add(GroupView(content.permissions.map { row($0, onRequest: actions.request) }, padding: Self.groupPadding * unit))
        if content.permissions.contains(where: { !$0.isGranted }) { add(styles.paragraph(text(.pageHint), .quietLabelColor, width: innerWidth), below: 8) }
        add(section(text(.pageDataTitle), text(.pageData)))
        let stop = content.stopShortcut.map { text(.pageStop, $0, text(.menuStopAll)) } ?? text(.pageStopNoShortcut, text(.menuStopAll))
        add(section(text(.pageStopTitle), stop), below: 14)
        add(footer(isReady: content.isReady, actions), below: 18)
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
        let texts = styles.stack([
            NSTextField.wrapping("Polypointer", font: styles.font(.title2, .semibold), color: .labelColor, width: width),
            styles.paragraph(text(.pageWhat), width: width),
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
            state = styles.marked("checkmark.circle.fill", .systemGreen, word)
        } else {
            let button = PageButton(text(.permissionRequest), styles) { onRequest(row.permission) }
            button.setAccessibilityLabel(text(.permissionRequestLabel, name))
            button.setAccessibilityHelp(text(.permissionMissing))
            state = button
        }
        let line = NSStackView(views: [title, space, state])
        line.widthAnchor.constraint(equalToConstant: width).isActive = true
        return styles.stack([line, styles.paragraph(text(use), .quietLabelColor, width: width)], spacing: 3)
    }

    private func footer(isReady: Bool, _ actions: Actions) -> NSView {
        let connect = PageButton(text(.menuConnect), styles, onPress: actions.connect), space = NSView()
        let done = PageButton.done(text, styles, onPress: actions.done)
        connect.controlSize = .large
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let ready = NSTextField(labelWithString: text(.pageReady))
        ready.font = styles.font(.body, .semibold)
        let line = NSStackView(views: (isReady ? [styles.marked("checkmark.circle.fill", .systemGreen, ready)] : []) + [space, connect, done])
        line.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        return line
    }

    private func section(_ title: String, _ body: String) -> NSView {
        styles.stack([
            NSTextField.wrapping(title, font: styles.font(.body, .semibold), color: .labelColor, width: innerWidth),
            styles.paragraph(body, width: innerWidth),
        ], spacing: 3)
    }
}

/// The window of the page. It reads the permissions again whenever the person comes back to it, because the system
/// does not announce changes.
@MainActor
final class StartPage: NSObject, NSWindowDelegate {
    private let center: PermissionCenter
    private let text: Localizer
    private let connect: @MainActor () -> Void
    private let onClose: @MainActor () -> Void
    private let content: @MainActor () -> StartPageView.Content
    private var shown: StartPageView.Content?
    private var window: NSWindow?

    /// `onClose` runs when the person closes the page.
    init(
        center: PermissionCenter, text: Localizer, connect: @escaping @MainActor () -> Void = {}, onClose: @escaping @MainActor () -> Void = {},
        content: @escaping @MainActor () -> StartPageView.Content
    ) {
        self.center = center
        self.text = text
        self.connect = connect
        self.onClose = onClose
        self.content = content
        super.init()
        center.onChange = { [weak self] in self?.reload() }
    }

    func open() { prepared().openAsPage() }

    /// Something outside of the page may have changed what it says.
    func update() {
        if window?.isVisible == true, content() != shown { reload() }
    }

    /// The window with the page as it is now, not on the screen yet.
    func prepared() -> NSWindow {
        let window = window ?? makeWindow()
        self.window = window
        reload()
        return window
    }

    /// The app ends, which says nothing about the person.
    func close() {
        window?.delegate = nil
        window?.close()
    }

    func windowDidBecomeKey(_ notification: Notification) { reload() }

    func windowWillClose(_ notification: Notification) { onClose() }

    private func reload() {
        guard let window else { return }
        let content = content()
        shown = content
        let room = (window.screen ?? NSScreen.main).map { $0.visibleFrame.height - (window.frame.height - window.contentLayoutRect.height) }
        let actions = StartPageView.Actions(
            request: { [weak self] permission in
                self?.center.request(permission)
                self?.reload()
            },
            connect: connect, done: { [weak self] in self?.window?.performClose(nil) }
        )
        let view = TextStyles.largest(within: room) { StartPageView(content, text: text, styles: $0, actions: actions) }
        window.setPage(view)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow.page("Polypointer")
        window.delegate = self
        return window
    }
}
