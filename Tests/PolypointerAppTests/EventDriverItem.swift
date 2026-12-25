import CoreGraphics
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
@testable import AXDriver
@_spi(EventCase) @testable import EventDriver
@testable import GuardKit
@testable import PolypointerApp
@testable import SystemKit

/// Stands still until a test moves it, so that no test depends on how fast this Mac is.
private final class LookClock: EngineClock {
    private let base: any EngineClock
    private let state: Mutex<Moment>

    init(_ base: any EngineClock) {
        self.base = base
        state = Mutex(base.now)
    }

    var now: Moment { state.withLock { $0 } }
    func advance(by duration: Duration) { state.withLock { $0 = $0 + duration } }
    func sleep(until deadline: Moment) async throws { try await base.sleep(until: deadline) }
}

private struct StillPerson: PersonInput {
    var isPressing: Bool? { false }
    var isPressingKey: Bool? { false }
    var isSecureInputOn: Bool { false }
    func holds(_ input: HeldInput) -> Bool { false }
    func isComposing() async -> Bool? { false }
}

private struct SteadyWatchdog: HoldReporting {
    struct Watch: HoldWatch { func stop() {} }
    var isAvailable: Bool { true }
    func willHold(_ input: HeldInput, in sink: InputSink, for limit: Duration) async -> HoldID? { HoldID(number: 1) }
    func didRelease(_ hold: HoldID) {}
    func letGoSoon(_ hold: HoldID, within limit: Duration) {}
    func whenLost(_ lost: @escaping @Sendable () -> Void) -> any HoldWatch { Watch() }
}

/// Posts nothing. The canvas shows that something arrived.
private struct CanvasHands: ProcessHands {
    let app: FakeAccessibleApp
    let canvas: Int32
    func processStart(_ pid: Int32) -> ProcessStart? { ProcessStart(seconds: 1, microseconds: 0) }
    func post(_ event: CGEvent, to pid: Int32) { app.change(canvas) { $0.value = .number(1) } }
}

private struct QuietDesk: EventDesk {
    let services: SystemServices
    func scene(since mark: HumanFocusMark?) -> EventScene? {
        (try? services.catalog.windows()).map { EventScene(focus: services.focus.trail(since: mark), windows: $0, order: []) }
    }
    func person(within limit: Duration) -> PersonTrace { PersonTrace() }
    func isRunning(_ pid: Int32) -> Bool { true }
}

extension ShownItem {
    /// A canvas that accessibility can only read, in the row that belongs to "Alice".
    static func forEvents(_ app: FakeAccessibleApp) -> ShownItem {
        let canvas: Int32 = 62
        app.add(canvas, .init(role: "AXGroup", label: "Canvas"), to: 50)
        app.setHit(canvas)
        let shared = SharedClock()
        return ShownItem(
            connect: { services, base in
                let clock = shared.make(base), accessibility = app.driver(services, clock)
                let driver = EventDriver(
                    permission: EventPermission(clicks: true, scrolls: true), targets: AccessibilityEventTargets(driver: accessibility),
                    desk: QuietDesk(services: services),
                    verify: VerifyOnlyGuard(
                        person: StillPerson(), hands: CanvasHands(app: app, canvas: canvas), holds: SteadyWatchdog(), clock: clock),
                    clock: clock
                )
                return Drivers(backends: [driver], readers: [AccessibilityReader(driver: accessibility)])
            },
            elements: [.press: "Canvas", .scroll: "Canvas"],
            change: { app.change(52) { $0.value = .text("Bob") } }, hasActed: { app.hasValue(canvas) },
            whileAuthorized: { shared.advance(by: EventTicket.life) }
        )
    }
}

/// The clock exists only once the app is put together.
private final class SharedClock: Sendable {
    private let clock = Mutex<LookClock?>(nil)

    func make(_ base: any EngineClock) -> LookClock {
        let made = LookClock(base)
        clock.withLock { $0 = made }
        return made
    }

    func advance(by duration: Duration) { clock.withLock { $0 }?.advance(by: duration) }
}
