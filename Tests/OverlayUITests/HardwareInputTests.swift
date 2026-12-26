import AppKit
import Testing
@testable import OverlayUI

struct HardwareInputTests {
    let hardware = FakeHardware()

    @Test func onlyEventsFromADeviceAreAccepted() {
        let real = hardware.click()
        #expect(hardware.policy.accepts(real))
        let changes: [(inout InputFacts) -> Void] = [
            { $0.sourcePID = 4242 }, { $0.sourcePID = nil }, { $0.sourceStateID = nil }, { $0.sourceStateID = -1 },
            { $0.sourceStateID = 77 }, { $0.userData = 1 },
        ]
        for change in changes {
            var changed = real
            change(&changed)
            #expect(!hardware.policy.accepts(changed), "\(changed)")
        }
    }

    @Test(arguments: [0, 1] as [Int64])
    func bothSharedStatesAreAccepted(state: Int64) {
        var click = hardware.click()
        click.sourceStateID = state
        #expect(hardware.policy.accepts(click))
    }

    @Test func theTimeOfTheClickDoesNotMatter() {
        for stamp in [-5.0, 0, 5] {
            var click = hardware.click()
            click.timestamp += stamp
            #expect(hardware.policy.accepts(click))
        }
    }

    @Test func aPostedClickIsRefusedAlsoRightAfterARealOne() {
        let real = hardware.click()
        #expect(hardware.policy.accepts(real))
        #expect(!hardware.policy.accepts(hardware.postedClick()))
        #expect(hardware.policy.accepts(real))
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
