import AppKit
import SeatCore
import SeatEngine

/// Display links and timers that run now. Both are zero while no cursor moves and no prompt is open.
public struct OverlayActivity: Equatable, Sendable {
    public let displayLinks: Int
    public let timers: Int
}

/// The visible part of the app: cursors, menu, stop shortcut, prompts and the permission page.
@MainActor
public final class SeatOverlay {
    public let prompts: PromptCenter
    public let permissions: PermissionCenter

    private let names: SeatNames
    private let deck: CursorDeck
    private let ticker: any FrameTicker
    private let control: StopControl
    private let hotKey: StopHotKey
    private let promptPanel: PromptPanel?
    private var menu: StatusMenu!
    private var permissionWindow: PermissionWindow?
    private var board = SeatBoard()
    private let watch: EngineWatch
    private var watching: [Task<Void, Never>] = []
    private var isShutDown = false
    private var displayObserver: (any NSObjectProtocol)?

    /// `control` is the app's `SeatHost`, and `limits` are the limits it was created with. Nothing
    /// here resumes except the human's click on the resume prompt. `appItems` are menu items the
    /// app adds, for example "Quit".
    public convenience init(
        control: any SeatControl, directory: any SeatDirectory, limits: EngineLimits = EngineLimits(),
        promptTimeout: Duration = .seconds(60), appItems: @escaping @MainActor () -> [NSMenuItem] = { [] }
    ) {
        let names = SeatNames(directory: directory, text: Localizer())
        let panel = PromptPanel(names: names)
        let ticker = DisplayLinkTicker()
        let deck = CursorDeck(
            ticker: ticker, displays: { Displays.current() },
            reduceMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
            measure: { CursorView.tagWidth($0) },
            makeSurface: { CursorPanel(style: $0, label: names.text(.seatCursor, $0.name)) }
        )
        self.init(
            control: control, names: names, deck: deck, ticker: ticker, registrar: SystemHotKeyRegistrar(),
            prompts: PromptCenter(
                clock: SystemEngineClock(), timeout: promptTimeout, engineTimeout: limits.confirmationTimeout,
                policy: HardwareInputPolicy(), surface: panel
            ),
            promptPanel: panel, permissions: PermissionCenter(access: SystemPermissionAccess()),
            appItems: appItems
        )
        panel.center = prompts
    }

    init(
        control: any SeatControl, names: SeatNames, deck: CursorDeck, ticker: any FrameTicker, registrar: any HotKeyRegistrar,
        prompts: PromptCenter, promptPanel: PromptPanel?, permissions: PermissionCenter,
        appItems: @escaping @MainActor () -> [NSMenuItem]
    ) {
        self.names = names
        self.deck = deck
        self.ticker = ticker
        self.prompts = prompts
        self.promptPanel = promptPanel
        self.permissions = permissions
        self.control = StopControl(stopAll: { await control.stopAll() }, resumeAll: { await control.resume() })
        watch = EngineWatch(control: control)
        hotKey = StopHotKey(registrar: registrar)
        menu = StatusMenu(
            text: names.text, stop: { [weak self] in self?.stopAll() }, resume: { [weak self] in self?.askToResume() },
            openPermissions: { [weak self] in self?.openPermissions() }, appItems: appItems,
            refresh: { [weak self] in
                self?.watch.refresh()
                self?.updateMenu()
            }
        )
        prompts.onRequest = { [watch] in watch.refresh() }
        updateMenu()
    }

    public var activity: OverlayActivity {
        OverlayActivity(displayLinks: ticker.isRunning ? 1 : 0, timers: prompts.timers.count)
    }

    /// Shows the menu bar icon, registers the stop shortcut and follows the engine. Call once.
    public func start() {
        menu.install()
        displayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.displaysChanged() } }
        follow()
    }

    /// Removes everything from the screen for good, denies open prompts and refuses later ones.
    public func shutDown() {
        isShutDown = true
        for task in watching { task.cancel() }
        watching = []
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
        displayObserver = nil
        hotKey.disable()
        prompts.close()
        deck.closeAll()
        permissionWindow?.close()
        menu.remove()
    }

    func follow() {
        hotKey.enable { [weak self] in self?.stopAll() }
        updateMenu()
        watching = watch.start { [weak self] in self?.show($0) }
    }

    func show(_ state: SeatBoard) {
        guard !isShutDown else { return }
        let before = board.seats
        let isNewStop = (state.snapshot?.stopEpoch ?? 0) > (board.snapshot?.stopEpoch ?? 0)
        board = state
        if isNewStop {
            control.noteStop()
            prompts.cancelAll()
        }
        for seat in before where board[seat.id] == nil { deck.close(seat.id) }
        for seat in board.seats where !before.contains(seat) { place(seat) }
        updateMenu()
    }

    func displaysChanged() {
        deck.displaysChanged { [board, names] id in board[id].flatMap(names.spot) }
        promptPanel?.reposition()
    }

    /// Stops every seat. All of the app's own ways to stop must come through here, because only
    /// then is the order of stops and resumes certain. Open prompts are denied at once.
    @discardableResult
    public func stopAll() -> Task<Void, Never> {
        let stop = control.stop()
        prompts.cancelAll()
        return refreshed(after: stop)
    }

    /// A menu item can be pressed through accessibility or a synthetic click, so resuming goes
    /// through the prompt, which only a device click can approve.
    @discardableResult
    func askToResume() -> Task<Void, Never>? {
        guard board.snapshot?.isStopped == true else { return nil }
        let mark = control.mark
        return Task {
            guard await prompts.answer(.resume) == .approved else { return }
            await refreshed(after: control.resume(decidedAfter: mark)).value
        }
    }

    /// The engine sends no event for a stop or resume that changes nothing.
    private func refreshed(after task: Task<Void, Never>) -> Task<Void, Never> {
        Task { [watch] in
            await task.value
            watch.refresh()
        }
    }

    var menuItems: [NSMenuItem] { menu.menu.items }

    private func place(_ seat: SeatBoard.Seat) {
        let style = CursorStyle(slot: seat.id.slot, name: names.seat(seat.id))
        deck.place(seat.id, style: style, at: names.spot(of: seat))
    }

    private func updateMenu() {
        menu.show(MenuModel(board: board, names: names, hotKey: hotKey.status))
    }

    private func openPermissions() {
        let window = permissionWindow ?? PermissionWindow(center: permissions, text: names.text)
        permissionWindow = window
        window.open()
    }
}
