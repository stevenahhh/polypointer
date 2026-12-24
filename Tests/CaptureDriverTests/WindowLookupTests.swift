import CoreGraphics
import Darwin
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Testing
@testable import CaptureDriver
@testable import SystemKit

private struct ListedWindows: WindowServer {
    let listed: [WindowInfo]?

    func windows() -> [WindowInfo]? { listed }
}

private struct NoAccessibility: AccessibilitySystem {
    func windows(pid: Int32) throws -> [AXWindow] { [] }
    func focusedWindow(pid: Int32) throws -> AXWindow? { nil }
    func isPutAway(_ window: AXWindow, pid: Int32) -> Bool { false }
    func tabBars(of window: AXWindow) throws -> [[AXTab]] { [] }
    func observeFocus(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation { throw AXFailure(code: -1) }
    func observeLayout(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation { throw AXFailure(code: -1) }
    func observeClose(of window: AXWindow, pid: Int32, _ onClose: @escaping @Sendable () -> Void) throws -> any AXObservation {
        throw AXFailure(code: -1)
    }
}

struct WindowLookupTests {
    private let own = WindowRef(pid: getpid(), windowID: 7)

    private func lookup(_ listed: [WindowInfo]?) -> LiveWindowLookup {
        let services = SystemServices(clock: FakeClock(), server: ListedWindows(listed: listed), accessibility: NoAccessibility())
        return LiveWindowLookup(catalog: services.catalog)
    }

    @Test func processAndIdentifierMustBothMatch() throws {
        let start = ProcessStart(seconds: 5, microseconds: 6)
        let frame = CGRect(x: -40, y: 25, width: 640, height: 480)
        let lookup = lookup([
            WindowInfo(window: WindowRef(pid: 1, windowID: 7), frame: .zero),
            WindowInfo(window: own, frame: frame, isOnScreen: false, processStart: start),
        ])
        let facts = try #require(try lookup.facts(of: own))
        #expect(facts.size == frame.size && !facts.isOnScreen)
        #expect(facts.process == start)
        #expect(try lookup.facts(of: WindowRef(pid: getpid(), windowID: 8)) == nil)
        #expect(try lookup.facts(of: WindowRef(pid: 2, windowID: 7)) == nil)
    }

    @Test func aMissingListIsAnErrorAndNotAMissingWindow() {
        #expect(throws: WindowCatalogError.listUnavailable) { try lookup(nil).facts(of: own) }
    }
}
