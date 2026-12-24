import AppKit

final class PermissionView: NSView {
    private static let width: CGFloat = 480
    private static let margin: CGFloat = 20
    private static let spacing: CGFloat = 16
    private static var innerWidth: CGFloat { width - 2 * margin }

    init(rows: [PermissionCenter.Row], text: Localizer, onRequest: @escaping @MainActor (Permission) -> Void) {
        super.init(frame: .zero)
        let stack = NSStackView(views: [Self.label(text(.permissionIntro), size: 13, color: .labelColor, width: Self.innerWidth)])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        for row in rows {
            let view = Self.row(row, text: text, onRequest: onRequest)
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.margin),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.margin),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Self.margin),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.margin),
        ])
        setFrameSize(fittingSize)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    private static func row(
        _ row: PermissionCenter.Row, text: Localizer, onRequest: @escaping @MainActor (Permission) -> Void
    ) -> NSView {
        let (name, use): (Message, Message) = switch row.permission {
        case .accessibility: (.permissionAccessibility, .permissionAccessibilityUse)
        case .screenRecording: (.permissionScreenRecording, .permissionScreenRecordingUse)
        case .inputMonitoring: (.permissionInputMonitoring, .permissionInputMonitoringUse)
        }
        let state: NSView
        if row.isGranted {
            let granted = NSTextField(labelWithString: text(.permissionGranted))
            granted.textColor = .secondaryLabelColor
            state = granted
        } else {
            let button = RequestButton(title: text(.permissionRequest)) { onRequest(row.permission) }
            button.setAccessibilityLabel(text(.permissionRequestLabel, text(name)))
            button.setAccessibilityHelp(text(.permissionMissing))
            state = button
        }
        // A wrapping label has no width of its own, so it gets what the state leaves over.
        let textWidth = innerWidth - spacing - ceil(state.fittingSize.width)
        let texts = NSStackView(views: [
            label(text(name), size: 13, weight: .semibold, color: .labelColor, width: textWidth),
            label(text(use), size: 12, color: .secondaryLabelColor, width: textWidth),
        ])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 3
        texts.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
        let line = NSStackView(views: [texts, state])
        line.spacing = spacing
        return line
    }

    private static func label(
        _ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor, width: CGFloat
    ) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.isSelectable = false
        label.lineBreakStrategy = .hangulWordPriority
        label.preferredMaxLayoutWidth = width
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    private final class RequestButton: NSButton {
        private let onPress: @MainActor () -> Void

        init(title: String, onPress: @escaping @MainActor () -> Void) {
            self.onPress = onPress
            super.init(frame: .zero)
            self.title = title
            bezelStyle = .push
            target = self
            action = #selector(pressed)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

        @objc private func pressed() { onPress() }
    }
}

/// The permission page. It reads the grants again whenever the human comes back to it, because
/// the system does not announce changes.
@MainActor
final class PermissionWindow: NSObject, NSWindowDelegate {
    private let center: PermissionCenter
    private let text: Localizer
    private var window: NSWindow?

    init(center: PermissionCenter, text: Localizer) {
        self.center = center
        self.text = text
        super.init()
        center.onChange = { [weak self] in self?.reload() }
    }

    /// Opened by the human from the menu, so it may take focus.
    func open() {
        let window = window ?? makeWindow()
        self.window = window
        reload()
        window.center()
        NSApplication.shared.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }

    func windowDidBecomeKey(_ notification: Notification) { reload() }

    private func reload() {
        guard let window else { return }
        let view = PermissionView(rows: center.rows, text: text) { [weak self] permission in
            self?.center.request(permission)
            self?.reload()
        }
        window.contentView = view
        window.setContentSize(view.fittingSize)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = text(.permissionTitle)
        window.isReleasedWhenClosed = false
        window.delegate = self
        return window
    }
}
