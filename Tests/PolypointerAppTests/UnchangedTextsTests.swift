import CoreGraphics
@_spi(PermitMint) import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import SystemKit
import Testing
@testable import AXDriver
@testable import OverlayUI
@testable import PolypointerApp

enum Way: CaseIterable {
    case press, select, type, scroll

    func call(_ element: String) -> (tool: String, arguments: [String: Any]) {
        let target = ["element": element]
        return switch self {
        case .press, .select: ("click", ["target": target, "risky": true])
        case .type: ("type_text", ["target": target, "text": "X", "risky": true])
        case .scroll: ("scroll", ["target": target, "dy": 100, "risky": true])
        }
    }
}

enum Change: CaseIterable { case none, beforeTheDriver, whileItIsAuthorized }

/// What every driver has to bring to the test below: a window with an item that belongs to "Alice", and in it an
/// element for each way to act.
struct ShownItem: Sendable {
    let connect: @Sendable (SystemServices, any EngineClock) -> Drivers
    /// By their labels. A way that the driver does not have is left out.
    let elements: [Way: String]
    /// Alice becomes Bob. It is a text of the item that the prompt does not show.
    let change: @Sendable () -> Void
    let hasActed: @Sendable () -> Bool
    /// A driver that cannot look again once it is authorized has to refuse when that took longer than its look is good for.
    /// This lets so much time pass.
    var whileAuthorized: @Sendable () -> Void = {}
}

enum DriverUnderTest: CaseIterable {
    case accessibility, events, browser

    /// A row with the texts of "Alice" and more than the prompt shows.
    private static func row() -> FakeAccessibleApp {
        let app = FakeAccessibleApp()
        app.add(40, .init(role: "AXTable"))
        app.add(50, .init(role: "AXRow"), to: 40)
        for (id, text) in [(Int32(51), "1"), (52, "Alice"), (53, "2"), (54, "3"), (55, "4")] {
            app.add(id, .init(role: "AXStaticText", value: .text(text)), to: 50)
        }
        return app
    }

    var item: ShownItem {
        switch self {
        case .events: return .forEvents(Self.row())
        case .accessibility:
            let app = Self.row()
            app.addButton(56, "Delete", to: 50)
            app.add(57, .init(role: "AXImage", label: "Photo", settable: [.selected]), to: 50)
            app.add(58, .init(role: "AXTextArea", label: "Note", value: .text("abc"), isField: true), to: 50)
            app.add(59, .init(role: "AXScrollArea", frame: CGRect(x: 510, y: 50, width: 80, height: 100), scrollBar: 61), to: 50)
            app.add(60, .init(role: "AXImage", label: "Page", frame: CGRect(x: 510, y: 50, width: 80, height: 1100)), to: 59)
            app.add(61, .init(role: "AXScrollBar", value: .number(0), settable: [.value]), to: 59)
            return ShownItem(
                connect: { services, clock in
                    let driver = app.driver(services, clock)
                    return Drivers(backends: [driver], readers: [AccessibilityReader(driver: driver)])
                },
                elements: [.press: "Delete", .select: "Photo", .type: "Note", .scroll: "Page"],
                change: { app.change(52) { $0.value = .text("Bob") } }, hasActed: { app.hasActed }
            )
        case .browser:
            let page = FakeWebPage()
            return ShownItem(
                connect: { page.drivers($0, $1) }, elements: [.press: "Delete", .type: "Note", .scroll: "Page"],
                change: { page.rename() }, hasActed: { page.hasActed }
            )
        }
    }
}

/// Gives the driver a permit that asks for the same, and makes the change before the driver begins or while it is
/// authorized. Then the driver has looked already, and only another look right before its event can notice.
private final class ChangingBackend: InputBackend {
    private final class Relay: PermitValidity {
        let currentEpoch: UInt64
        let stopSignal = StopSignal()
        private let events = Mutex(0)
        private let whileAuthorizing: @Sendable () -> Void

        init(epoch: UInt64, whileAuthorizing: @escaping @Sendable () -> Void) {
            currentEpoch = epoch
            self.whileAuthorizing = whileAuthorizing
        }

        var hasEvents: Bool { events.withLock { $0 > 0 } }

        func authorizeEvent(deadline: Moment, unless refusal: ActionError?) throws(ActionError) {
            if let refusal { throw refusal }
            let isFirst = events.withLock { events in
                events += 1
                return events == 1
            }
            if isFirst { whileAuthorizing() }
        }
    }

    private let driver: any InputBackend
    private let when: Change
    private let change: @Sendable () -> Void
    private let failure = Mutex<ActionError?>(nil)

    init(_ driver: any InputBackend, _ when: Change, change: @escaping @Sendable () -> Void) {
        (self.driver, self.when, self.change) = (driver, when, change)
    }

    var kind: BackendKind { driver.kind }
    var error: ActionError? { failure.withLock { $0 } }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { driver.offer(intent, context: context) }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        let mustBeUnchanged = permit.textsMustBeUnchanged
        #expect(mustBeUnchanged)
        if when == .beforeTheDriver { change() }
        let relay = Relay(epoch: permit.epoch) { [when, change] in if when == .whileItIsAuthorized { change() } }
        let own = ActionPermit(
            seat: permit.seat, window: permit.window, guardPlan: permit.guardPlan, epoch: permit.epoch, deadline: permit.deadline,
            textsMustBeUnchanged: mustBeUnchanged, validity: relay
        )
        do throws(ActionError) {
            let delivery = try await driver.perform(intent, permit: own)
            // The engine has to hear of the events as well.
            if relay.hasEvents { try permit.authorize(texts: .compared) }
            return delivery
        } catch {
            failure.withLock { $0 = error }
            throw error
        }
    }

    func releaseAll(seat: SeatID) async { await driver.releaseAll(seat: seat) }
}

/// The permit believes a driver that says it compared the texts, so every driver has to pass this.
@MainActor
@Suite struct UnchangedTextsTests {
    @Test(arguments: DriverUnderTest.allCases, Way.allCases.flatMap { way in Change.allCases.map { (way, $0) } })
    func aTextThatChangesAfterThePermitEndsTheAction(driver: DriverUnderTest, when: (way: Way, change: Change)) async throws {
        let item = driver.item
        guard let label = item.elements[when.way] else { return }
        var wrapped: ChangingBackend?
        let app = try TestApp(connect: { services, clock in
            let drivers = item.connect(services, clock)
            let backend = ChangingBackend(drivers.backends[0], when.change, change: {
                item.change()
                if when.change == .whileItIsAuthorized { item.whileAuthorized() }
            })
            wrapped = backend
            return Drivers(backends: [backend], readers: drivers.readers)
        })
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        let elements = try #require(try await agent.call("observe")["elements"] as? [[String: Any]])
        let element = try #require(elements.first(where: { $0["label"] as? String == label }))
        let call = when.way.call(try #require(element["ref"] as? String))

        async let answer = agent.call(call.tool, call.arguments) as [String: Any]
        guard case .action(let request) = try await app.answer(.approve) else {
            Issue.record("another prompt was shown")
            return
        }
        #expect(request.surroundings.texts?.contains("Alice") == false)
        let receipt = try await answer, isUnchanged = when.change == .none
        // This one looks no more after its ticket, and notices by the age of its look.
        let isLate = driver == .events && when.change == .whileItIsAuthorized
        #expect(wrapped?.error == (isUnchanged ? nil : .notDispatched(isLate ? .lookTooOld : .surroundingsChanged)), "\(receipt)")
        #expect((receipt["reason"] as? String == "approval_void") == !isUnchanged, "\(receipt)")
        #expect(item.hasActed() == isUnchanged)
        await app.stop()
    }
}
