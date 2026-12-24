import SeatCore
import Synchronization
import SystemKit
import Testing
@testable import AXDriver
@testable import OverlayUI
@testable import PolypointerApp

/// What every driver has to bring to the test below: a window in which a button "Delete" belongs to "Alice".
struct ShownItem: Sendable {
    let connect: @Sendable (SystemServices, any EngineClock) -> Drivers
    /// Alice becomes Bob. It is a text of the item that the prompt does not show.
    let change: @Sendable () -> Void
    let hasPressed: @Sendable () -> Bool
}

enum DriverUnderTest: CaseIterable {
    case accessibility, browser

    var item: ShownItem {
        switch self {
        case .accessibility:
            let app = FakeAccessibleApp()
            app.add(40, .init(role: "AXTable"))
            app.add(50, .init(role: "AXRow"), to: 40)
            for (id, text) in [(Int32(51), "1"), (52, "Alice"), (53, "2"), (54, "3"), (55, "4")] {
                app.add(id, .init(role: "AXStaticText", value: .text(text)), to: 50)
            }
            app.addButton(56, "Delete", to: 50)
            return ShownItem(
                connect: { services, clock in
                    let driver = app.driver(services, clock)
                    return Drivers(backends: [driver], readers: [AccessibilityReader(driver: driver)])
                },
                change: { app.change(52) { $0.value = .text("Bob") } },
                hasPressed: { !app.pressed.isEmpty }
            )
        case .browser:
            let page = FakeWebPage()
            return ShownItem(
                connect: { page.drivers($0, $1) }, change: { page.rename("Bob") }, hasPressed: { page.hasPressed }
            )
        }
    }
}

/// Runs `change` when the driver has got its permit, and keeps the answer of the driver.
private final class AfterThePermit: InputBackend {
    private let driver: any InputBackend
    private let change: @Sendable () -> Void
    private let failure = Mutex<ActionError?>(nil)

    init(_ driver: any InputBackend, change: @escaping @Sendable () -> Void) {
        self.driver = driver
        self.change = change
    }

    var kind: BackendKind { driver.kind }
    var error: ActionError? { failure.withLock { $0 } }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { driver.offer(intent, context: context) }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        let mustBeUnchanged = permit.textsMustBeUnchanged
        #expect(mustBeUnchanged)
        change()
        do throws(ActionError) {
            return try await driver.perform(intent, permit: permit)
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
    @Test(arguments: DriverUnderTest.allCases, [true, false])
    func aTextThatChangesAfterThePermitEndsTheAction(driver: DriverUnderTest, changes: Bool) async throws {
        let item = driver.item
        var wrapped: AfterThePermit?
        let app = try TestApp(connect: { services, clock in
            let drivers = item.connect(services, clock)
            let backend = AfterThePermit(drivers.backends[0]) { if changes { item.change() } }
            wrapped = backend
            return Drivers(backends: [backend], readers: drivers.readers)
        })
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        let elements = try #require(try await agent.call("observe")["elements"] as? [[String: Any]])
        let button = try #require(elements.first(where: { $0["label"] as? String == "Delete" }))
        let delete = try #require(button["ref"] as? String)

        async let answer = agent.call("click", ["target": ["element": delete]]) as [String: Any]
        guard case .action(let request) = try await app.answer(.approve) else {
            Issue.record("another prompt was shown")
            return
        }
        #expect(request.surroundings.texts?.contains("Alice") == false)
        let receipt = try await answer
        #expect(receipt["outcome"] as? String == (changes ? "refused" : "done"), "\(receipt)")
        #expect(receipt["reason"] as? String == (changes ? "approval_void" : nil), "\(receipt)")
        #expect(wrapped?.error == (changes ? .notDispatched(.surroundingsChanged) : nil))
        #expect(item.hasPressed() == !changes)
        await app.stop()
    }
}
