import AppKit
import SeatCore
@testable import OverlayUI

/// The whole overlay with fake drawing, frames, shortcut and permissions.
@MainActor
final class OverlayHarness {
    let directory = FakeDirectory()
    let cursors: DeckHarness
    let prompt = PromptHarness()
    let registrar = FakeRegistrar()
    let control: FakeControl
    let access = FakePermissionAccess()
    private(set) var overlay: SeatOverlay!
    private(set) var spoken: [String] = []
    var paused: [PausedApp] = []
    private(set) var allowed: [PausedApp] = []
    let allowances = Counter()
    private var traces = SeatTraces()

    /// `engine` replaces the fake engine. `panel` is one that shows nothing.
    init(engine: (any SeatControl)? = nil, language: String = "en", cursors: DeckHarness = DeckHarness(), panel: PromptPanel? = nil) {
        self.cursors = cursors
        control = FakeControl()
        access.granted = Set(Permission.allCases)
        overlay = SeatOverlay(
            control: engine ?? control, clock: InstantClock(), names: SeatNames(directory: directory, text: Localizer(preferences: [language])),
            deck: cursors.deck, ticker: cursors.ticker, registrar: registrar, prompts: prompt.center, promptPanel: panel,
            permissions: PermissionCenter(access: access),
            app: AppPart(
                pausedApps: { [unowned self] in paused },
                allowAgain: { [unowned self] app in
                    allowed.append(app)
                    paused.removeAll { $0 == app }
                    allowances.add()
                },
                items: { [NSMenuItem(title: "Quit", action: nil, keyEquivalent: "")] }
            ),
            announce: { [unowned self] in spoken.append($0) }
        )
    }

    /// The change happens in the engine, and the overlay shows the state after it.
    func apply(_ event: CursorEvent) {
        traces.apply(control.change(event))
        showEngine()
    }

    func showEngine() { overlay.show(SeatBoard(snapshot: control.truth, traces: traces)) }

    /// Returns once no timer runs; pauses and cancelled timers end by themselves.
    func timersEnd() async throws {
        try await within { [overlay = overlay!] in while await overlay.activity.timers > 0 { await Task.yield() } }
    }

    var titles: [String] { overlay.menuItems.map(\.title) }
    /// Of the rows below the first one.
    var details: [String] { overlay.menuItems.dropFirst().compactMap(\.subtitle) }

    func press(_ index: Int) {
        let item = overlay.menuItems[index]
        if item.isEnabled, let action = item.action { _ = item.target?.perform(action, with: item) }
    }
}
