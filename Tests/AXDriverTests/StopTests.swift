import CoreGraphics
import Foundation
import SeatCore
import Synchronization
import Testing
@testable import AXDriver
@testable import SystemKit

/// The driver has its authorization and looks at the window again, which can take seconds.
@Suite struct StopTests {
    enum Way: CaseIterable { case press, select, insertAtCaret, setText, scroll, makeMain }

    private func setUp(_ way: Way) async throws -> (Harness, Intent) {
        let app = FakeApp()
        let harness = Harness(app: app, calls: app, windows: app, makesWindowMain: way == .makeMain)
        let target = Target.element
        switch way {
        case .press, .makeMain:
            app.addButton(10, "Save")
            if way == .makeMain { app.change { ($0.focused, $0.main) = (FakeApp.humanWindow, FakeApp.humanWindow) } }
            return (harness, .click(target(try await harness.ref("Save"))))
        case .select:
            app.add(10, "AXRow", label: "Inbox") { $0.settable = [.selected] }
            return (harness, .click(target(try await harness.ref("Inbox"))))
        case .insertAtCaret, .setText:
            app.addField(10, "abc", caret: way == .insertAtCaret ? NSRange(location: 1, length: 0) : nil)
            return (harness, .typeText("X", into: target(try await harness.ref("AXTextArea"))))
        case .scroll:
            app.add(30, "AXScrollArea") { area in
                area.attributes.frame = CGRect(x: 500, y: 30, width: 200, height: 100)
                area.links = [.verticalScrollBar: 32]
            }
            app.add(31, "AXTextArea", label: "Page", to: 30) { $0.attributes.frame = CGRect(x: 500, y: 30, width: 200, height: 1100) }
            app.add(32, "AXScrollBar", value: .number(0), to: 30) { $0.settable = [.value] }
            return (harness, .scroll(target(try await harness.ref("Page")), dx: 0, dy: 100))
        }
    }

    /// Without the stop the same action goes out, so the test looks at the right place.
    @Test(arguments: Way.allCases, [true, false]) func aStopDuringTheLastLookEndsEveryWayToAct(way: Way, isStopped: Bool) async throws {
        let (harness, intent) = try await setUp(way), app = harness.app
        let held = Mutex<Blocker?>(nil), isHeld = Signal()
        harness.validity.during(1) {
            held.withLock { $0 = app.hang(.match) }
            isHeld.fire()
        }
        let action = harness.start(intent)
        try await within { await isHeld.wait() }
        let look = try #require(held.withLock { $0 })
        try await look.entered()
        if isStopped { harness.validity.stop() }
        look.open()
        let error = try await harness.end(action).error
        #expect((error == .stopped) == isStopped)
        #expect((app.pressed + app.sets).isEmpty == isStopped)
    }
}
