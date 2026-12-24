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
    private var reader: Task<Void, Never>?
    private var displayObserver: (any NSObjectProtocol)?

    /// `stopAll` and `resume` are the engine host's; nothing here resumes except the human's
    /// click on the resume prompt. `appItems` are menu items the app adds, for example "Quit".
    public convenience init(
        directory: any SeatDirectory, promptTimeout: Duration = .seconds(60),
        appItems: @escaping @MainActor () -> [NSMenuItem] = { [] },
        stopAll: @escaping @Sendable () async -> Void, resume: @escaping @Sendable () async -> Void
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
            names: names, deck: deck, ticker: ticker, registrar: SystemHotKeyRegistrar(),
            prompts: PromptCenter(clock: SystemEngineClock(), timeout: promptTimeout, policy: HardwareInputPolicy(), surface: panel),
            promptPanel: panel, permissions: PermissionCenter(access: SystemPermissionAccess()),
            appItems: appItems, stopAll: stopAll, resume: resume
        )
        panel.center = prompts
    }

    init(
        names: SeatNames, deck: CursorDeck, ticker: any FrameTicker, registrar: any HotKeyRegistrar,
        prompts: PromptCenter, promptPanel: PromptPanel?, permissions: PermissionCenter,
        appItems: @escaping @MainActor () -> [NSMenuItem],
        stopAll: @escaping @Sendable () async -> Void, resume: @escaping @Sendable () async -> Void
    ) {
        self.names = names
        self.deck = deck
        self.ticker = ticker
        self.prompts = prompts
        self.promptPanel = promptPanel
        self.permissions = permissions
        control = StopControl(stopAll: stopAll, resumeAll: resume)
        hotKey = StopHotKey(registrar: registrar)
        menu = StatusMenu(
            text: names.text, stop: { [weak self] in self?.stop() }, resume: { [weak self] in self?.askToResume() },
            openPermissions: { [weak self] in self?.openPermissions() }, appItems: appItems,
            refresh: { [weak self] in self?.updateMenu() }
        )
        updateMenu()
    }

    public var activity: OverlayActivity {
        OverlayActivity(displayLinks: ticker.isRunning ? 1 : 0, timers: prompts.liveTimers)
    }

    /// Shows the menu bar icon, registers the stop shortcut and follows `stream`.
    public func start(_ stream: any CursorStream) {
        menu.install()
        displayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.displaysChanged() } }
        follow(stream)
    }

    /// Removes everything from the screen and denies open prompts.
    public func shutDown() {
        reader?.cancel()
        reader = nil
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
        displayObserver = nil
        hotKey.disable()
        prompts.cancelAll()
        deck.closeAll()
        permissionWindow?.close()
        menu.remove()
    }

    func follow(_ stream: any CursorStream) {
        hotKey.enable { [weak self] in self?.stop() }
        updateMenu()
        // Subscribed before this returns, so no later event is missed.
        let events = stream.cursorEvents()
        reader = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled else { return }
                self?.apply(event)
            }
        }
    }

    func apply(_ event: CursorEvent) {
        let before = board.seats
        board.apply(event)
        if case .stopped = event { prompts.cancelAll() }
        for seat in before where board[seat.id] == nil { deck.close(seat.id) }
        for seat in board.seats where !before.contains(seat) { place(seat) }
        updateMenu()
    }

    func displaysChanged() {
        deck.displaysChanged { [board, names] id in board[id].flatMap(names.spot) }
        promptPanel?.reposition()
    }

    /// Open prompts are denied here as well, without waiting for the engine's answer.
    @discardableResult
    func stop() -> Task<Void, Never> {
        prompts.cancelAll()
        return control.stop()
    }

    /// A menu item can be pressed through accessibility or a synthetic click, so resuming goes
    /// through the prompt, which only a device click can approve.
    @discardableResult
    func askToResume() -> Task<Void, Never>? {
        guard board.isStopped else { return nil }
        return Task {
            guard await prompts.answer(.resume) == .approved else { return }
            await control.resume().value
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
