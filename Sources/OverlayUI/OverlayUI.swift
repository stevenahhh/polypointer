import AppKit
import SeatCore
import SeatEngine

/// Display links and timers that run now. Both are zero at rest: no cursor moves, no prompt is
/// open, and the pause after the last look at the engine is over.
public struct OverlayActivity: Equatable, Sendable {
    public let displayLinks: Int
    public let timers: Int
}

/// The visible part of the app: cursors, menu, stop shortcut, prompts and the start page.
@MainActor
public final class SeatOverlay {
    public let prompts: PromptCenter
    public let permissions: PermissionCenter
    /// The apps that asked to connect, in the order of the person's answers.
    public var answeredApps: [AnsweredApp] = [] { didSet { updateMenu() } }

    private let names: SeatNames
    private let deck: CursorDeck
    private let ticker: any FrameTicker
    private let engine: any SeatControl
    private let control: StopControl
    private let resumeQuestion: ResumeQuestion
    private let hotKey: StopHotKey
    private let promptPanel: PromptPanel?
    private(set) var menu: StatusMenu!
    private var startPage: StartPage?
    private lazy var connectWindow = ConnectWindow(command: app.command, text: names.text)
    private var board = SeatBoard()
    private let watch: EngineWatch
    private let announce: @MainActor (String) -> Void
    private let app: AppPart
    private var isShutDown = false
    /// Set by a stop with the shortcut, never by the menu, the lock or an agent.
    private(set) var shortcutProof: ShortcutProof?
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    /// `control` is the app's `SeatHost`, and `limits` are the limits it was created with. Nothing
    /// here resumes except a click on the resume prompt that `HardwareInputPolicy` accepts.
    public convenience init(
        control: any SeatControl, directory: any SeatDirectory, limits: EngineLimits = EngineLimits(),
        promptTimeout: Duration = .seconds(60), app: AppPart = AppPart()
    ) {
        let names = SeatNames(directory: directory, text: Localizer())
        let panel = PromptPanel(names: names)
        let ticker = DisplayLinkTicker()
        let clock = SystemEngineClock()
        let deck = CursorDeck(
            ticker: ticker, displays: { Displays.current() },
            reduceMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
            measure: { CursorView.tagWidth($0) },
            makeSurface: { CursorPanel(style: $0, label: names.text(.seatCursor, $0.name)) }
        )
        self.init(
            control: control, clock: clock, names: names, deck: deck, ticker: ticker, registrar: SystemHotKeyRegistrar(),
            prompts: PromptCenter(
                clock: clock, timeout: promptTimeout, engineTimeout: limits.confirmationTimeout,
                policy: HardwareInputPolicy(), surface: panel
            ),
            promptPanel: panel, permissions: PermissionCenter(access: SystemPermissionAccess()),
            app: app, announce: PromptPanel.postAnnouncement
        )
        panel.center = prompts
    }

    init(
        control: any SeatControl, clock: any EngineClock, names: SeatNames, deck: CursorDeck, ticker: any FrameTicker,
        registrar: any HotKeyRegistrar, prompts: PromptCenter, promptPanel: PromptPanel?, permissions: PermissionCenter,
        app: AppPart = AppPart(), announce: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        self.announce = announce
        self.app = app
        self.names = names
        self.deck = deck
        self.ticker = ticker
        self.prompts = prompts
        self.promptPanel = promptPanel
        self.permissions = permissions
        engine = control
        self.control = StopControl(
            stopEpoch: { await control.snapshot().stopEpoch }, beginStop: { control.beginStop(for: $0) },
            resumeAll: { await control.resume(since: $0) }
        )
        watch = EngineWatch(control: control, clock: clock)
        resumeQuestion = ResumeQuestion(prompts: prompts, control: self.control) { [watch] in watch.refresh() }
        hotKey = StopHotKey(registrar: registrar)
        menu = StatusMenu(
            text: names.text, stop: { [weak self] in self?.stopAll() }, resume: { [weak self] in self?.askToResume() },
            openPermissions: { [weak self] in self?.openStartPage() },
            openConnect: { [weak self] in self?.openConnectWindow() },
            allowClicks: { [weak self] in self?.askToAllowClicks(in: $0) },
            choose: { [weak self] in self?.prompts.choose($0) },
            takeBack: { [weak self] in
                // Its next question is shown in spite of the pause after a denial.
                if !$0.isAllowed { self?.prompts.choose($0.app) }
                app.takeBack($0)
            },
            showDenied: { [weak self] in self?.prompts.showDenied(of: $0) },
            appItems: app.items,
            refresh: { [weak self] in
                self?.watch.refresh()
                self?.renewStopShortcut()
            }
        )
        prompts.onChange = { [weak self] in
            self?.watch.refreshSoon()
            self?.redraw()
        }
        prompts.beforeAnswer = { [weak self] in self?.redraw() }
        promptPanel?.hasStopShortcut = { [weak self] in
            self?.renewStopShortcut()
            return self?.hotKey.status != .unavailable
        }
        updateMenu()
    }

    public var activity: OverlayActivity {
        OverlayActivity(displayLinks: ticker.isRunning ? 1 : 0, timers: prompts.timers.count + watch.liveTimers)
    }

    /// Shows the menu bar icon, registers the stop shortcut and follows the engine. Call once.
    public func start() {
        menu.install()
        observe(.default, NSApplication.didChangeScreenParametersNotification) { $0.displaysChanged() }
        for change in [
            NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification,
        ] { observe(NSWorkspace.shared.notificationCenter, change) { $0.windowsChanged() } }
        follow()
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @MainActor (SeatOverlay) -> Void) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }))
    }

    /// Removes everything from the screen for good, denies open prompts and refuses later ones.
    /// The engine runs on, so stop it first: from here on nothing on screen can.
    public func shutDown() {
        isShutDown = true
        watch.stop()
        for observer in observers { observer.center.removeObserver(observer.token) }
        observers = []
        hotKey.disable()
        prompts.close()
        deck.closeAll()
        startPage?.close()
        connectWindow.close()
        menu.remove()
    }

    /// Draws what the app says by now and looks at the engine again. Call it also after a window closed: the menu
    /// names none that is gone.
    public func refresh() {
        redraw()
        watch.refresh()
    }

    /// Registers the shortcut again, the wanted one if it is free by now. Call it when the person comes back, for
    /// example after sleep.
    public func renewStopShortcut() {
        let before = hotKey.registered
        hotKey.renew()
        // The press proved that one, not another one and not none.
        if hotKey.registered != before { shortcutProof = nil }
        updateMenu()
    }

    func follow() {
        hotKey.enable { [weak self] in self?.stopByShortcut() }
        updateMenu()
        watch.start { [weak self] in self?.show($0) }
    }

    /// Cursors, menu and prompts are drawn together, so they show a stop at the same moment.
    func show(_ state: SeatBoard) {
        guard !isShutDown else { return }
        let before = board, epoch = state.snapshot?.stopEpoch ?? 0
        board = state
        board.unseenStop = engine.unseenStop(since: epoch)
        if control.noteStops(epoch: latestEpoch(from: epoch)) { prompts.cancelAll() }
        if let now = board.isStopped, let old = before.isStopped, now != old {
            announce(now ? MenuModel.announcement(of: board.stopCause, names.text) : names.text(.resumeAnnounced))
        }
        for seat in before.seats where board[seat.id] == nil { deck.close(seat.id) }
        placeCursors()
        updateMenu()
    }

    /// Every stop counts one, also before the engine tells of it, so a second one is not taken for the first.
    private func latestEpoch(from epoch: UInt64) -> UInt64 {
        var epoch = epoch
        while engine.unseenStop(since: epoch) != nil { epoch += 1 }
        return epoch
    }

    /// Draws what is known, with a stop that the engine has not told of yet.
    private func redraw() { show(board) }

    func displaysChanged() {
        deck.displaysChanged { [board, names] id in board[id].flatMap(names.spot) }
        placeCursors()
        promptPanel?.reposition()
    }

    /// Another window can cover a cursor's place now. The window server can be a moment behind the
    /// notification, so the look at the engine that follows places the cursors once more.
    func windowsChanged() {
        placeCursors()
        watch.refreshSoon()
    }

    /// Stops every seat. All of the app's own ways to stop must come through here, because only
    /// then is the order of stops and resumes certain. Open prompts are denied at once, and the stop is
    /// drawn when this returns, however long the engine takes to tell of it.
    @discardableResult
    public func stopAll(for cause: StopCause = .humanStop) -> Task<Void, Never> {
        let stop = control.stop(for: cause)
        prompts.cancelAll(for: stop)
        redraw()
        return Task { [watch] in
            await stop.value
            // The engine sends no event for a stop that changes nothing.
            watch.refresh()
        }
    }

    /// The start page vouches for the shortcut only after a press of it has stopped the engine, so nothing else may set it.
    /// What it tells depends on whether an agent was there to stop.
    @discardableResult
    func stopByShortcut() -> Task<Void, Never> {
        let proof: ShortcutProof = board.seats.isEmpty ? .noAgent : .agentsStopped
        let stop = stopAll()
        return Task { [weak self] in
            await stop.value
            guard let self, !isShutDown else { return }
            shortcutProof = proof
            updateMenu()
            // The page is the one place that says it. The announcement of the stop itself does not say that the shortcut did it.
            if startPage?.isOpen == true { announce(names.text(proof.message)) }
        }
    }

    @discardableResult
    func askToResume() -> Task<Void, Never>? {
        board.snapshot?.isStopped == true ? resumeQuestion.ask(after: board.stopCause) : nil
    }

    /// Call it when the person can see the screen again, after the Mac slept, the screen was locked or another user was at it.
    /// If the agents were stopped for that, the question whether they may go on comes up by itself, once.
    @discardableResult
    public func offerToResume() -> Task<Void, Never> {
        let mark = control.mark
        return Task { await resumeQuestion.offer(in: engine.snapshot(), seenAfter: mark) }
    }

    /// Through the prompt, like resuming and for the same reason.
    private func askToAllowClicks(in paused: PausedApp) {
        Task {
            guard await prompts.answer(.pausedApp(paused)) == .approved else { return }
            app.allowAgain(paused)
            updateMenu()
        }
    }

    var menuItems: [NSMenuItem] { menu.menu.items }

    /// A cursor stands only where the person sees the window it acts in. The menu lists every seat.
    private func placeCursors() {
        guard !isShutDown, !board.seats.isEmpty else { return }
        let stack = names.directory.windowsInView(), waiting = prompts.waitingSeats
        for seat in board.seats {
            let state: CursorStyle.State = switch seat.activity {
            case _ where board.isStopped == true: .stopped
            case _ where waiting.contains(seat.id): .waiting
            case .acting: .acting
            default: .idle
            }
            let style = CursorStyle(slot: seat.id.slot, name: names.cursor(seat.id), state: state)
            let spot = names.spot(of: seat).flatMap { spot in seat.lease.map { stack.shows($0, at: spot) } == true ? spot : nil }
            deck.place(seat.id, style: style, at: spot)
        }
    }

    private func updateMenu() {
        menu.show(MenuModel(
            board: board, waiting: prompts.waitingSeats, heldBack: prompts.heldBack, names: names, hotKey: hotKey.status,
            isAsking: prompts.openRequests > 0, unanswered: prompts.unansweredSeats, missing: permissions.missing, problem: app.problem(),
            answered: answeredApps, paused: app.pausedApps(), repeating: prompts.repeatingSeats
        ))
        startPage?.update()
    }

    var startPageContent: StartPageView.Content {
        StartPageView.Content(
            permissions: permissions.rows, stopShortcut: hotKey.registered?.symbols, problem: app.problem(),
            shortcutProof: shortcutProof, isStopped: board.isStopped == true
        )
    }

    /// The page with what the app does and needs. The person asked for it, so it takes the focus.
    public func openStartPage() {
        guard !isShutDown else { return }
        let page = startPage ?? StartPage(
            center: permissions, text: names.text, connect: { [weak self] in self?.openConnectWindow() },
            resume: { [weak self] in self?.askToResume() }, onClose: app.pageClosed, content: { [unowned self] in startPageContent }
        )
        startPage = page
        page.open()
    }

    private func openConnectWindow() {
        if !isShutDown { connectWindow.open() }
    }
}
