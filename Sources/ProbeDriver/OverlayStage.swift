import AppKit
import OverlayUI
import SeatCore
import SeatEngine
import Synchronization

/// Does nothing to any window. It can fail an action and hold back the release that follows.
private final class ScriptedBackend: InputBackend {
    let kind = BackendKind.cdp
    private struct State {
        var clicks = 0
        var holdsRelease = false
        var held: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())

    /// Clicks that were really carried out, so each was approved.
    var clicks: Int { state.withLock { $0.clicks } }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        // The windows of the stage are scripted, so no text around a target changes.
        try permit.authorize(texts: .compared)
        if intent.kind == .scroll { throw .dispatchedUnverified(Observation("scripted failure")) }
        if intent.kind == .click { state.withLock { $0.clicks += 1 } }
        return Delivery(proof: .verified(Observation("scripted")), guardReport: .clean)
    }

    func releaseAll(seat: SeatID) async {
        await withCheckedContinuation { continuation in
            let isHeld = state.withLock { state in
                if state.holdsRelease { state.held.append(continuation) }
                return state.holdsRelease
            }
            if !isHeld { continuation.resume() }
        }
    }

    func holdReleases() { state.withLock { $0.holdsRelease = true } }

    func letReleasesReturn() {
        let held = state.withLock { state in
            defer { (state.holdsRelease, state.held) = (false, []) }
            return state.held
        }
        for continuation in held { continuation.resume() }
    }
}

/// Only clicks ask the human.
private struct ScriptedRisk: RiskClassifier {
    /// The engine asks nobody about a target whose surroundings are unknown.
    var surroundings = Surroundings.none

    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        guard case .click(.point(let point), _) = intent else { return RiskAssessment(level: .safe) }
        return RiskAssessment(level: .risky, label: "Test \(point.x)", identity: "test-button", surroundings: surroundings)
    }
}

private struct UnknownFocus: HumanFocusSource {
    func trail(since mark: HumanFocusMark?) -> HumanFocusTrail { HumanFocusLog(.noKeyWindow(frontApp: nil)).trail(since: mark) }
}

/// The engine needs the gate before the overlay exists.
private final class PromptGate: ConfirmationGate {
    let prompt = Mutex<(any ConfirmationPrompt)?>(nil)
    private let count = Mutex(0)

    /// How often the engine wanted to ask the human.
    var asked: Int { count.withLock { $0 } }

    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        count.withLock { $0 += 1 }
        return await prompt.withLock { $0 }?.ask(request) ?? .denied
    }
}

/// Says where the windows of the seats are. The harness decides, so cursors can be put anywhere.
@MainActor
final class ScriptedDirectory: SeatDirectory {
    var frames: [SeatCore.WindowRef: CGRect] = [:]
    func name(of seat: SeatID) -> String? { nil }
    func describe(_ window: SeatCore.WindowRef) -> WindowDescription? {
        frames[window].map { WindowDescription(appName: "ProbeTarget", title: "Test", frame: $0) }
    }
    func location(of element: ElementRef, in window: SeatCore.WindowRef) -> WindowPoint? { nil }
    func windowsInView() -> WindowStack { .unknown }
}

/// The action behind one prompt.
/// The item "Features on This Mac" as the app has it, with a submenu that says whether it is open.
@MainActor
final class OpenSubmenu: NSObject, NSMenuDelegate {
    let item = NSMenuItem(title: "Features on This Mac", action: nil, keyEquivalent: "")
    private(set) var isOpen = false
    private(set) var closedAt: Double?

    override init() {
        super.init()
        let menu = NSMenu()
        menu.autoenablesItems = false
        for title in ["Test 1", "Test 2"] {
            let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            row.isEnabled = false
            menu.addItem(row)
        }
        menu.delegate = self
        item.submenu = menu
    }

    func menuWillOpen(_ menu: NSMenu) { (isOpen, closedAt) = (true, nil) }
    func menuDidClose(_ menu: NSMenu) { (isOpen, closedAt) = (false, ProcessInfo.processInfo.systemUptime) }
}

struct MenuItemPlace {
    let title: String
    let frame: CGRect

    /// The frame of the item with this title, if there is exactly one and it can be seen.
    static func only(_ title: String, in items: [MenuItemPlace]) -> CGRect? {
        let found = items.filter { $0.title == title }
        return found.count == 1 && !title.isEmpty && !found[0].frame.isEmpty ? found[0].frame : nil
    }
}

/// Why an action brought up no prompt.
struct NoPrompt: Error { let reason: String }

@MainActor
final class Question {
    fileprivate(set) var shownAt = 0.0
    private(set) var receipt: ActionReceipt?
    private let task: Task<ActionReceipt, Never>

    init(_ task: Task<ActionReceipt, Never>) {
        self.task = task
        Task { receipt = await task.value }
    }

    /// How the action ended, in the words of the engine. They hold no text of an app.
    var ending: String { receipt.map { "\($0.outcome)" } ?? "no receipt" }

    func cancel() { task.cancel() }
}

/// The real overlay on the real engine, with scripted parts below. It uses only what the app can use.
@MainActor
final class OverlayStage {
    /// What `PromptCenter` waits before it takes a click, and a little more.
    static let settle = 0.6
    private(set) var overlay: SeatOverlay!
    let host: SeatHost
    let directory = ScriptedDirectory()
    private(set) var seats: [SeatID] = []
    let windows: [SeatCore.WindowRef]
    private let backend = ScriptedBackend()
    private let gate = PromptGate()
    /// Leads to the menu, which the overlay does not offer.
    private let ownItem = NSMenuItem(title: "ProbeDriver", action: nil, keyEquivalent: "")
    private(set) var menuIsOpen = false
    private(set) var menuClosedAt: Double?
    /// How often the item for the stop was used, by a click or by its key.
    private(set) var stopItemUses = 0
    private(set) var stopItemUsedAt: Double?
    private var observers: [any NSObjectProtocol] = []

    /// Only for the cases: the app adds such an item to the menu, the overlay has none.
    let submenu: OpenSubmenu?

    init(pid: pid_t, promptTimeout: Duration = .seconds(60), hasSubmenu: Bool = false, onMenuOpened: @escaping @MainActor () -> Void = {}) throws {
        let limits = EngineLimits(confirmationTimeout: promptTimeout, releaseTimeout: .seconds(1))
        submenu = hasSubmenu ? OpenSubmenu() : nil
        host = try Self.makeHost(backend, ScriptedRisk(), gate, limits)
        windows = (1...4).map { SeatCore.WindowRef(pid: pid, windowID: UInt32($0)) }
        overlay = SeatOverlay(
            control: host, directory: directory, limits: limits, promptTimeout: promptTimeout,
            app: AppPart(items: { [ownItem, submenu] in [ownItem] + (submenu.map { [$0.item] } ?? []) })
        )
        gate.prompt.withLock { [prompts = overlay.prompts] in $0 = prompts }
        for (name, opened) in [(NSMenu.didBeginTrackingNotification, true), (NSMenu.didEndTrackingNotification, false)] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.menuIsOpen = opened
                    self?.menuClosedAt = opened ? nil : ProcessInfo.processInfo.systemUptime
                    if opened { onMenuOpened() }
                }
            })
        }
        observers.append(Self.observeUses { [weak self] item in
            if let self, let stopItem, item == ObjectIdentifier(stopItem) {
                stopItemUses += 1
                stopItemUsedAt = ProcessInfo.processInfo.systemUptime
            }
        })
        Run.atExit { [weak self] in self?.end() }
    }

    private static func makeHost(_ backend: ScriptedBackend, _ risk: ScriptedRisk, _ gate: PromptGate, _ limits: EngineLimits) throws -> SeatHost {
        SeatHost(
            backends: [backend], humanFocus: UnknownFocus(), denyList: try .bundled(), classifier: risk, gate: gate, limits: limits
        )
    }

    /// Each question is about a target of its own, because the overlay does not show again what the owner just denied. The
    /// next one is a hundredth of a point further, so no cursor moves visibly.
    private static func click(_ question: Int = 0) -> Intent { .click(.point(WindowPoint(x: 40 + Double(question) / 100, y: 40))) }
    private var questions = 0
    private static let bundle = "local.polypointer.probe-target"

    /// What the real engine does with the scripted click, without an overlay: whether it wants to ask the human,
    /// and how the action ends when nobody approves. `surroundings` replace those of the cases.
    static func dryRun(surroundings: Surroundings? = nil) async throws -> (asked: Int, outcome: ActionReceipt.Outcome) {
        let gate = PromptGate()
        let host = try makeHost(ScriptedBackend(), surroundings.map { ScriptedRisk(surroundings: $0) } ?? ScriptedRisk(), gate, EngineLimits())
        let seat = try await host.engine.openSeat()
        try await host.engine.lease(LeaseCandidate(window: SeatCore.WindowRef(pid: 1, windowID: 1), bundleIdentifier: bundle), for: seat)
        let receipt = await host.engine.perform(click(), seat: seat)
        return (gate.asked, receipt.outcome)
    }

    /// Shows the menu bar icon and opens four seats, with the cursors in `frame`.
    func start(in frame: CGRect) async throws {
        overlay.start()
        for window in windows {
            directory.frames[window] = frame
            let seat = try await host.engine.openSeat()
            try await host.engine.lease(LeaseCandidate(window: window, bundleIdentifier: Self.bundle), for: seat)
            seats.append(seat)
        }
    }

    func end() {
        backend.letReleasesReturn()
        menu?.cancelTracking()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        overlay.shutDown()
    }

    /// The event loop of AppKit, without which no window of this process receives a click. It must not
    /// start inside a block of the main queue, because then no later block would run.
    static func startAppKit() async {
        NSApplication.shared.setActivationPolicy(.accessory)
        await withCheckedContinuation { continuation in
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
                DispatchQueue.main.async { continuation.resume() }
                MainActor.assumeIsolated { NSApplication.shared.run() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    /// Looks every 5 ms until `condition` holds, at most `timeout` seconds.
    static func wait(_ timeout: Double, until condition: @MainActor () async -> Bool) async -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            if await condition() { return true }
            guard ProcessInfo.processInfo.systemUptime < end else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Lets the event that was just seen reach its window. AppKit delivers it before the next block runs.
    static func delivered() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    // MARK: Prompts

    var promptPanel: NSPanel? {
        NSApp.windows.lazy.compactMap { $0 as? NSPanel }.first { $0.identifier == PromptPart.panel && $0.isVisible }
    }

    var promptButtons: (deny: NSView, allow: NSView)? { promptPanel?.contentView.flatMap(Self.promptButtons) }

    /// Found by their names, whatever the layout and the texts are.
    static func promptButtons(in content: NSView) -> (deny: NSView, allow: NSView)? {
        guard let deny = view(PromptPart.deny, in: content), let allow = view(PromptPart.approve, in: content) else { return nil }
        return (deny, allow)
    }

    static func buttonsTakePresses(in content: NSView) -> Bool {
        promptButtons(in: content).map { [$0.deny, $0.allow].allSatisfy { ($0 as? NSControl)?.isEnabled == true } } ?? false
    }

    /// Until the buttons of the open prompt take a press. Those of a new one do not at first, and a posted click
    /// that does nothing then would look like a refused one. False when it takes longer than a second.
    func waitForButtons() async -> Bool {
        await Self.wait(1) { self.promptPanel?.contentView.map(Self.buttonsTakePresses) ?? true }
    }

    private static func view(_ name: NSUserInterfaceItemIdentifier, in view: NSView) -> NSView? {
        view.identifier == name ? view : view.subviews.lazy.compactMap { Self.view(name, in: $0) }.first
    }

    /// The middle of a view, global with the origin at the top left.
    static func center(of view: NSView) -> CGPoint? {
        guard let window = view.window else { return nil }
        let frame = window.convertToScreen(view.convert(view.bounds, to: nil))
        return OverlayPoster.flip(CGPoint(x: frame.midX, y: frame.midY))
    }

    var clicksCarriedOut: Int { backend.clicks }

    /// An action the human must confirm, with its prompt on screen. Fails when the action ends without one, or
    /// after a second.
    func ask(seat: Int = 0) async throws(NoPrompt) -> Question {
        let before = promptPanel?.contentView, asked = gate.asked
        questions += 1
        let question = Question(Task { [host, id = seats[seat], click = Self.click(questions)] in await host.engine.perform(click, seat: id) })
        func isShown() -> Bool { promptPanel?.contentView.map { $0 !== before } ?? false }
        _ = await Self.wait(1) { isShown() || question.receipt != nil }
        if isShown(), question.receipt == nil {
            question.shownAt = ProcessInfo.processInfo.systemUptime
            return question
        }
        let wasAsked = gate.asked != asked
        let panel = NSApp.windows.first { $0.identifier == PromptPart.panel }
        let screen = panel.map { $0.isVisible ? "its panel is visible, with the old prompt or none" : "its panel is not visible" } ?? "it has no panel"
        question.cancel()
        _ = await Self.wait(1) { question.receipt != nil }
        throw NoPrompt(reason: Self.noPrompt(wasAsked: wasAsked, screen: screen, ending: question.ending))
    }

    static func noPrompt(wasAsked: Bool, screen: String, ending: String) -> String {
        (wasAsked ? "the engine asked, but the prompt did not appear: \(screen)" : "the engine did not ask") + "; the action ended as \(ending)"
    }

    /// Ends the prompt without an answer and waits until it is gone.
    func withdraw(_ question: Question) async -> Bool {
        question.cancel()
        return await Self.wait(1) { question.receipt != nil }
    }

    /// Moves the prompt so that Allow lies under `point`.
    func putAllow(under point: CGPoint) {
        guard let panel = promptPanel, let allow = promptButtons?.allow, let now = Self.center(of: allow) else { return }
        panel.setFrameOrigin(CGPoint(x: panel.frame.minX + point.x - now.x, y: panel.frame.minY - (point.y - now.y)))
    }

    // MARK: Cursors

    /// A safe action at a point of the seat's window, which moves its cursor there.
    func moveCursor(_ seat: Int, to point: WindowPoint) async {
        _ = await host.engine.perform(.hover(.point(point)), seat: seats[seat])
    }

    /// In the order of their creation, so by seat.
    var cursorPanels: [NSPanel] {
        NSApp.windows.compactMap { $0 as? NSPanel }.filter { $0.isVisible && $0.ignoresMouseEvents && $0.level == .statusBar }
            .sorted { $0.windowNumber < $1.windowNumber }
    }

    var isAtRest: Bool { overlay.activity.displayLinks == 0 && overlay.activity.timers == 0 }

    // MARK: Stop and menu

    func stopCount() async -> UInt64 { await host.snapshot().stopEpoch }

    var menu: NSMenu? { ownItem.menu }

    /// Stands between the status item and the first separator: status, stop, resume.
    /// With the shortcut, which the menu draws at the end of the line.
    var stopTitle: String { stopItem.map(Self.line) ?? "" }

    var stopItem: NSMenuItem? { menu.flatMap { $0.items.count > 1 ? $0.items[1] : nil } }

    /// Calls back right before the action of any menu item.
    static func observeUses(_ onUse: @escaping @MainActor (ObjectIdentifier) -> Void) -> any NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: NSMenu.willSendActionNotification, object: nil, queue: nil) { notification in
            guard let item = (notification.userInfo?["MenuItem"] as? NSMenuItem).map({ ObjectIdentifier($0) }) else { return }
            MainActor.assumeIsolated { onUse(item) }
        }
    }

    static func line(of item: NSMenuItem) -> String {
        let flags = item.keyEquivalentModifierMask
        let modifiers = [(NSEvent.ModifierFlags.control, "\u{2303}"), (.option, "\u{2325}"), (.shift, "\u{21E7}"), (.command, "\u{2318}")]
        guard let key = ["\u{1B}": "\u{238B}", "\u{8}": "\u{232B}"][item.keyEquivalent] else { return item.title }
        return item.title + "  " + modifiers.filter { flags.contains($0.0) }.map(\.1).joined() + key
    }

    var warnings: Int { menu?.items.count { $0.identifier == MenuPart.stuckInput } ?? 0 }

    var heldItems: [NSMenuItem] { menu?.items.filter { $0.representedObject is ConnectingApp } ?? [] }

    /// Clicks the menu bar icon. The menu runs its own event loop until it closes, so it must not start
    /// inside a block of the main queue.
    func openMenu() async -> Bool {
        guard let button = NSApp.windows.lazy.compactMap({ $0.contentView.flatMap(Self.statusButton) }).first else { return false }
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated { button.performClick(nil) }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return await Self.wait(1) { self.menuIsOpen }
    }

    /// Where the open menu shows the item with this title, global with the origin at the top left, as macOS tells
    /// assistive software. Nil when that is not certain. Must be called on the main thread, like every such question
    /// to the own process.
    func frame(ofItem title: String) -> CGRect? {
        let app = AXUIElementCreateApplication(getpid())
        func read(_ name: String, of element: AXUIElement) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        guard let bar = read(kAXExtrasMenuBarAttribute, of: app), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
        var items: [MenuItemPlace] = []
        var level = [bar as! AXUIElement]
        // The menu bar, its icon, the menu and the items.
        for _ in 0..<4 {
            for element in level where read(kAXRoleAttribute, of: element) as? String == kAXMenuItemRole {
                var origin = CGPoint.zero, size = CGSize.zero
                guard let place = read(kAXPositionAttribute, of: element), let extent = read(kAXSizeAttribute, of: element),
                      AXValueGetValue(place as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size)
                else { continue }
                items.append(MenuItemPlace(title: read(kAXTitleAttribute, of: element) as? String ?? "", frame: CGRect(origin: origin, size: size)))
            }
            level = level.flatMap { read(kAXChildrenAttribute, of: $0) as? [AXUIElement] ?? [] }
        }
        // Accessibility gives the title without the shortcut.
        guard let frame = MenuItemPlace.only(title, in: items) else { return nil }
        // The same question from the other side: what is at that point?
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(frame.midX), Float(frame.midY), &found) == .success, let found,
              read(kAXTitleAttribute, of: found) as? String == title
        else { return nil }
        return frame
    }

    func closeMenu() async -> Bool {
        menu?.cancelTracking()
        return await Self.wait(1) { !self.menuIsOpen }
    }

    private static func statusButton(in view: NSView) -> NSStatusBarButton? {
        (view as? NSStatusBarButton) ?? view.subviews.lazy.compactMap(statusButton).first
    }

    // MARK: Stuck input

    /// An action whose input is not released in time.
    func getStuck() async {
        backend.holdReleases()
        _ = await host.engine.perform(.scroll(.point(WindowPoint(x: 40, y: 40)), dx: 0, dy: 1), seat: seats[0])
    }

    /// The late release returns. No event tells the overlay.
    func letReleasesReturn() async -> Bool {
        backend.letReleasesReturn()
        return await Self.wait(1) { await self.host.snapshot().stuckInput.isEmpty }
    }
}
