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
        guard isEnabled else { return }
        highlight(true)
        onDown(InputFacts(event))
    }

    override func mouseDragged(with event: NSEvent) { highlight(isEnabled && contains(event)) }

    override func mouseUp(with event: NSEvent) {
        highlight(false)
        onUp(contains(event), InputFacts(event))
    }

    private func contains(_ event: NSEvent) -> Bool { bounds.contains(convert(event.locationInWindow, from: nil)) }
}

/// Shows prompts above other windows without taking key focus or activating the app.
final class PromptPanel: NSObject, PromptSurface, NSWindowDelegate {
    let panel = OverlayPanel(level: NSWindow.Level(NSWindow.Level.statusBar.rawValue + 1), clickThrough: false)
    private let names: SeatNames
    private let displays: @MainActor () -> [Display]
    private let activeDisplay: @MainActor () -> CGDirectDisplayID?
    private let present: @MainActor (NSPanel) -> Void
    private let announce: @MainActor (String) -> Void
    private let voiceOver: VoiceOverWatch
    private var state = PromptState()
    weak var center: PromptCenter?
    /// Asked when a prompt appears, because it can have waited behind another one.
    var hasStopShortcut: @MainActor () -> Bool = { true }

    init(
        names: SeatNames, displays: @escaping @MainActor () -> [Display] = { Displays.current() },
        activeDisplay: @escaping @MainActor () -> CGDirectDisplayID? = { NSScreen.main?.displayID },
        present: @escaping @MainActor (NSPanel) -> Void = { $0.orderFrontRegardless() },
        announce: @escaping @MainActor (String) -> Void = PromptPanel.postAnnouncement, voiceOver: VoiceOverWatch = .system()
    ) {
        self.names = names
        self.displays = displays
        self.activeDisplay = activeDisplay
        self.present = present
        self.announce = announce
        self.voiceOver = voiceOver
        super.init()
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.allowsToolTipsWhenApplicationIsInactive = true
        panel.identifier = PromptPart.panel
        panel.delegate = self
        // What was announced before VoiceOver was on, nobody heard.
        voiceOver.onTurnedOn = { [weak self] in
            guard let self, let view = self.view else { return }
            self.announce(view.content.announcement)
        }
    }

    private var view: PromptView? { panel.contentView as? PromptView }

    func show(_ subject: PromptSubject, id: UInt64) {
        state = PromptState()
        let view = view(of: subject, id: id)
        view.onResize = { [weak self] in self?.follow() }
        panel.contentView = view
        reposition()
        present(panel)
        announce(view.content.announcement)
    }

    /// As large as the text styles say, unless the display is too small for that.
    private func view(of subject: PromptSubject, id: UInt64) -> PromptView {
        let hasStopShortcut = hasStopShortcut()
        func view(_ styles: TextStyles) -> PromptView {
            PromptView(
                PromptContent(subject, names: names, styles: styles, hasStopShortcut: hasStopShortcut),
                isStrong: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                onDown: { [weak self] in self?.center?.mouseDown($0, prompt: id, input: $1) },
                onUp: { [weak self] in self?.center?.mouseUp($0, prompt: id, input: $1) }
            )
        }
        var styles = TextStyles(), fitting = view(styles)
        guard let room = display?.promptArea.height else { return fitting }
        if fitting.frame.height > room {
            styles.spacing = 0.6
            fitting = view(styles)
        }
        // Margins and buttons do not shrink with the text, so one step is not enough.
        while fitting.frame.height > room, styles.scale > 0.5 {
            styles.scale *= min(room / fitting.frame.height, 0.95)
            fitting = view(styles)
        }
        return fitting
    }

    func update(_ state: PromptState) {
        guard let view else { return }
        if state.isClickRefused, !self.state.isClickRefused { announce(view.content.refusal) }
        self.state = state
        view.update(state)
    }

    /// The view grew or shrank on its left side. What is on the right stays where it is, unless the person dragged
    /// the prompt so far to the left that the details would leave the display.
    private func follow() {
        let displays = displays()
        guard let view, let primary = displays.first else { return }
        let frame = Displays.flip(panel.frame, primaryHeight: primary.frame.height), size = view.frame.size
        let display = displays.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) } ?? primary
        let origin = CGPoint(x: max(frame.maxX - size.width, display.visibleFrame.minX), y: frame.minY)
        panel.move(to: CGRect(origin: origin, size: size), primaryHeight: primary.frame.height)
    }

    static func postAnnouncement(_ announcement: String) {
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: announcement, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    func windowDidMove(_ notification: Notification) { center?.promptMoved() }
    func windowDidResize(_ notification: Notification) { center?.promptMoved() }

    func hide() {
        panel.orderOut(nil)
        panel.contentView = nil
    }

    /// Where the person works.
    private var display: Display? {
        let displays = displays(), active = activeDisplay()
        return displays.first { $0.id == active } ?? displays.first
    }

    func reposition() {
        guard let view = panel.contentView, let display, let primary = displays().first else { return }
        panel.move(to: PromptContent.frame(size: view.fittingSize, on: display), primaryHeight: primary.frame.height)
    }
}
