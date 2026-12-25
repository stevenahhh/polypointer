import ApplicationServices
import SeatCore
import SystemKit
import Testing
@testable import AXDriver

/// Which answers of an app mean "the element has none", which may be compared, and which mean "could not be read", which refuses.
@Suite struct AbsenceTests {
    /// Every code of AXError.h (-25200 to -25214 and success), the numbers around them, and some far beyond.
    static let errors: [AXError] = (Array(-25230...(-25190)) + [-1, 0, 1, 1000]).compactMap { AXError(rawValue: $0) }

    /// kAXErrorNoValue: "The requested value or AXUIElementRef does not exist". kAXErrorAttributeUnsupported: "The attribute is not
    /// supported by the AXUIElementRef". kAXErrorActionUnsupported: "The action is not supported" (for a question about actions).
    /// kAXErrorNotImplemented: "the function or method is not implemented (this can be returned if a process does not support the
    /// accessibility API)", which is how an app that has no such attribute may say so; that one is a guess, not a measurement.
    static let absent: Set<Int32> = [-25212, -25205, -25206, -25208]

    private func failed(_ error: AXError) -> AnyObject {
        var error = error
        return AXValueCreate(.axError, &error)!
    }

    private func parse(_ found: [String: AnyObject]) throws -> AXAttributes { try LiveAccessibilityCalls.attributes(from: found) }

    @Test func everyCodeOfTheHeaderIsTried() {
        let numbers = Set(Self.errors.map(\.rawValue))
        #expect(numbers.isSuperset(of: Set(-25214...(-25200)).union([0])) && Self.absent.isSubset(of: numbers))
    }

    @Test(arguments: errors)
    func onlyTheAnswersOfAnElementThatHasNoneAreAbsence(number: AXError) throws {
        let isAbsence = Self.absent.contains(number.rawValue)
        #expect(AXCallFailure(number).isAbsence == isAbsence)
        let button: [String: AnyObject] = ["AXRole": "AXButton" as NSString]
        let isUnread = !isAbsence && number != .failure
        #expect(try parse(button.merging(["AXTitle": "Press" as NSString, "AXIdentifier": failed(number)]) { $1 }).unread
            .contains(.identifier) == isUnread)
        #expect(try parse(button.merging(["AXTitle": failed(number), "AXDescription": "Press" as NSString]) { $1 }).unread
            .contains(.label) == isUnread)
        #expect(try parse(button.merging(["AXTitle": "Press" as NSString, "AXEnabled": failed(number)]) { $1 }).unread
            .contains(.isEnabled) == !isAbsence)
        #expect(try parse(button.merging(["AXTitle": "Press" as NSString, "AXSelected": failed(number)]) { $1 }).unread
            .contains(.isSelected) == !isAbsence)
        #expect(try parse(button.merging(["AXTitle": "Press" as NSString, "AXExpanded": failed(number), "AXDisclosing": failed(number)]) { $1 }).unread
            .contains(.isExpanded) == !isAbsence)
        // Nothing but the answer for a missing identifier or title element differs, and a null is no answer to refuse.
        #expect(try parse(button.merging(["AXTitle": "Press" as NSString, "AXIdentifier": kCFNull]) { $1 }).unread.isEmpty)
    }

    private func addLamp() {
        app.add(8, "AXGroup")
        app.addButton(10, "Light", to: 8)
        app.add(20, "AXStaticText", value: .text("off"), to: 8)
        app.change { $0.onPress = { _, state in state.change(20) { $0.value = .text("on") } } }
    }

    let harness = Harness()
    var app: FakeApp { harness.app }

    /// A button without an identifier, observed and pressed while the app answers `number` for everything it does not have.
    private func press(whenAbsentIs number: AXError) async throws -> (error: ActionError?, last: EventTrail.Step?) {
        addLamp()
        app.change { $0.absentAnswer = number }
        let trail = EventTrail(clock: harness.clock)
        let driver = AccessibilityDriver(
            calls: app, windows: app, focus: harness.focus, lanes: harness.lanes, clock: harness.clock, trail: trail)
        let ref = try await within { try await driver.observe(FakeApp.leased) }.elements.first { $0.label == "Light" }!.ref
        trail.begin()
        let error = try await harness.attempt(.click(.element(ref)), with: driver)
        return (error, trail.steps.last)
    }

    @Test(arguments: errors)
    func aMissingIdentifierIsComparedOnlyWhenTheAppSaysThatItHasNone(number: AXError) async throws {
        let found = try await press(whenAbsentIs: number)
        if Self.absent.contains(number.rawValue) || number == .failure {
            #expect(found.error == nil)
            #expect(app.pressed == [10])
        } else {
            // This is what run 17 showed on the screen: staleElement, ended at checkContent.
            #expect(found.error == .notDispatched(.staleElement))
            #expect(found.last?.check == .checkContent && found.last?.part == .unreadIdentifier, "\(String(describing: found.last))")
            #expect(app.pressed.isEmpty)
            #expect(harness.validity.events == 0)
        }
    }
}
