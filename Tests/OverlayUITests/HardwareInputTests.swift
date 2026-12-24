import AppKit
import Testing
@testable import OverlayUI

struct HardwareInputTests {
    let hardware = FakeHardware()

    @Test func onlyEventsWithADeviceOriginAndDeviceActivityAreAccepted() {
        let real = hardware.click()
        #expect(hardware.policy.accepts(real, .down))
        let changes: [(inout InputFacts) -> Void] = [
            { $0.sourcePID = 4242 }, { $0.sourcePID = nil }, { $0.sourceStateID = -1 }, { $0.sourceStateID = 77 },
            { $0.userData = 1 }, { $0.timestamp += 5 },
        ]
        for change in changes {
            var changed = real
            change(&changed)
            #expect(!hardware.policy.accepts(changed, .down), "\(changed)")
        }
    }

    @Test func forgedFieldsFailWhenTheHardwareStateSawNoClickThen() {
        #expect(!hardware.policy.accepts(hardware.forgedClick(), .down))
        _ = hardware.click()
        hardware.pass(1)
        #expect(!hardware.policy.accepts(hardware.forgedClick(), .down))
    }

    @Test func eachHalfNeedsItsOwnSignal() {
        var policy = hardware.policy
        let click = hardware.click()
        policy.timeSince = { $0 == .down ? 0 : 100 }
        #expect(policy.accepts(click, .down))
        #expect(!policy.accepts(click, .up))
    }

    @Test(arguments: [nil, -1, .nan, .infinity] as [TimeInterval?])
    func aMissingOrImpossibleSignalRefuses(age: TimeInterval?) {
        var policy = hardware.policy
        policy.timeSince = { _ in age }
        #expect(!policy.accepts(hardware.click(), .down))
    }

    @Test func aSignalFromAnotherClickRefuses() {
        let forged = hardware.forgedClick()
        hardware.pass(1)
        _ = hardware.click()
        #expect(!hardware.policy.accepts(forged, .down))
    }

    @Test func aRealClickHandledLateIsStillAccepted() {
        let click = hardware.click()
        hardware.pass(3)
        #expect(hardware.policy.accepts(click, .down))
    }

    @Test(arguments: [ClickHalf.down, .up])
    func theSystemGivesTheSignalWithoutAnyPermission(half: ClickHalf) throws {
        #expect(try #require(HardwareInputPolicy().timeSince(half)) >= 0)
    }

    /// The events are created but never posted.
    @Test @MainActor func originFieldsAreReadFromTheEvent() throws {
        let origin = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left))
        origin.setIntegerValueField(.eventSourceUnixProcessID, value: 4242)
        origin.setIntegerValueField(.eventSourceUserData, value: 7)
        let facts = InputFacts(try #require(NSEvent(cgEvent: origin)))
        #expect(facts.sourcePID == 4242)
        #expect(facts.userData == 7)
    }
}
