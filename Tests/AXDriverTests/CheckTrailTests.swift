@_spi(PermitMint) import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit
import Testing
@testable import AXDriver

/// A press that ends as `staleElement` after `checkTarget`: the trail names which check inside it ended it, because a real app
/// cannot be asked what differed between its two looks.
@Suite struct CheckTrailTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    /// A row with a name and a button in cells of their own, as in a list: the row is an item, because another one is beside it.
    private func addRow(_ id: Int32, _ name: String) {
        app.add(id, "AXRow")
        app.add(id + 1, "AXCell", to: id)
        app.add(id + 2, "AXStaticText", value: .text(name), to: id + 1)
        app.add(id + 3, "AXCell", to: id)
        app.addButton(id + 4, "Delete", to: id + 3)
    }

    /// Presses "Delete" of the first row while `change` happens between the first look and the last one, and returns how it ended.
    private func press(whileThis change: @escaping @Sendable (FakeApp) -> Void) async throws -> (error: ActionError?, last: EventTrail.Step?) {
        addRow(10, "Alice")
        addRow(20, "Carol")
        let trail = EventTrail(clock: harness.clock)
        let driver = AccessibilityDriver(
            calls: app, windows: app, focus: harness.focus, lanes: harness.lanes, clock: harness.clock, trail: trail)
        let ref = try await within { try await driver.observe(FakeApp.leased) }.elements.first { $0.label == "Delete" }!.ref
        harness.validity.during(1) { [app] in change(app) }
        trail.begin()
        let error = try await within { [harness] in
            let permit = ActionPermit(
                seat: Harness.seat, window: FakeApp.leased, guardPlan: .verifyOnly, epoch: 1, deadline: harness.clock.now + Harness.timeout,
                textsMustBeUnchanged: false, validity: harness.validity)
            do throws(ActionError) {
                _ = try await driver.perform(.click(.element(ref)), permit: permit)
                return nil as ActionError?
            } catch { return error }
        }
        return (error, trail.steps.last)
    }

    @Test func anElementThatIsAnotherOneEndsAtThePath() async throws {
        let ended = try await press { app in app.change { $0.replace(14, with: 99) } }
        #expect(ended.error == .notDispatched(.staleElement))
        #expect(ended.last?.check == .checkPath, "\(String(describing: ended.last))")
    }

    @Test func aTextOfItsItemThatChangedEndsAtTheTextsAndNamesItsRole() async throws {
        let ended = try await press { app in app.change { $0.change(12) { $0.value = .text("Bob") } } }
        #expect(ended.error == .notDispatched(.staleElement))
        #expect(ended.last?.check == .checkTexts && ended.last?.role == "AXStaticText", "\(String(describing: ended.last))")
    }

    @Test func aPartOfItsItemThatCameEndsAtTheChildrenAndNamesItsRole() async throws {
        let ended = try await press { app in app.add(99, "AXStaticText", value: .text("New"), to: 11) }
        #expect(ended.error == .notDispatched(.staleElement))
        #expect(ended.last?.check == .checkChildren && ended.last?.role == "AXCell", "\(String(describing: ended.last))")
    }

    @Test func aLabelThatChangedEndsAtTheElementItself() async throws {
        let ended = try await press { app in app.change { $0.change(14) { $0.attributes.label = "Remove" } } }
        #expect(ended.error == .notDispatched(.staleElement))
        #expect(ended.last?.check == .checkContent, "\(String(describing: ended.last))")
    }
}
