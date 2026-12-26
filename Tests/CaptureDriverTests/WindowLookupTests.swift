import CoreGraphics
import Darwin
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import ApplicationServices
import Testing
@testable import CaptureDriver
@testable import SystemKit

private struct ListedWindows: WindowServer {
    let listed: [WindowInfo]?

    func windows() -> [WindowInfo]? { listed }
}

private struct NoAccessibility: AccessibilitySystem {
    func windows(pid: Int32) throws -> [AXWindow] { [] }
    func window(of element: AXElement, pid: Int32) throws -> AXWindow { throw AXFailure(code: -1) }
    func focusedWindow(pid: Int32) throws -> AXWindow? { nil }
    func isPutAway(_ window: AXWindow, pid: Int32) -> Bool { false }
    func tabBars(of window: AXWindow) throws -> [[AXTab]] { [] }
    func observeFocus(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation { throw AXFailure(code: -1) }
    func observeLayout(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation { throw AXFailure(code: -1) }
    func observeClose(of window: AXWindow, pid: Int32, _ onClose: @escaping @Sendable () -> Void) throws -> any AXObservation {
        throw AXFailure(code: -1)
    }
    func observeResize(of window: AXWindow, pid: Int32, _ onResize: @escaping @Sendable () -> Void) throws -> any AXObservation {
        throw AXFailure(code: -1)
    }
}

private final class OneWindow: AccessibilitySystem {
    private final class Observation: AXObservation {}
    static let shown = AXWindow(
        element: AXElement(AXUIElementCreateApplication(1)), title: "A", frame: CGRect(x: 0, y: 25, width: 640, height: 480))
    let resized = Mutex<(@Sendable () -> Void)?>(nil)
    let closed = Mutex<(@Sendable () -> Void)?>(nil)

    func windows(pid: Int32) throws -> [AXWindow] { [Self.shown] }
    func window(of element: AXElement, pid: Int32) throws -> AXWindow { Self.shown }
    func focusedWindow(pid: Int32) throws -> AXWindow? { Self.shown }
    func isPutAway(_ window: AXWindow, pid: Int32) -> Bool { false }
    func tabBars(of window: AXWindow) throws -> [[AXTab]] { [] }
    func observeFocus(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation { Observation() }
    func observeLayout(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation { Observation() }
    func observeClose(of window: AXWindow, pid: Int32, _ onClose: @escaping @Sendable () -> Void) throws -> any AXObservation {
        closed.withLock { $0 = onClose }
        return Observation()
    }
    func observeResize(of window: AXWindow, pid: Int32, _ onResize: @escaping @Sendable () -> Void) throws -> any AXObservation {
        resized.withLock { $0 = onResize }
        return Observation()
    }
}

struct WindowLookupTests {
    @Test func aReportedResizeOfAWatchedWindowShowsInTheFacts() async throws {
        let accessibility = OneWindow()
        let listed = WindowInfo(window: own, frame: OneWindow.shown.frame, title: "A")
        let catalog = SystemServices(clock: FakeClock(), server: ListedWindows(listed: [listed]), accessibility: accessibility).catalog
        #expect(try await within { try await catalog.watch(own) } == .watching)
        let lookup = LiveWindowLookup(catalog: catalog)
        let before = try #require(try lookup.facts(of: own))
        let report = try #require(accessibility.resized.withLock { $0 })
        report()
        let after = try #require(try lookup.facts(of: own))
        #expect(after.size == before.size && after.resizes != before.resizes)
    }

    @Test func aReportedCloseShowsInTheFactsWhileTheWindowIsStillListed() async throws {
        let accessibility = OneWindow()
        let listed = WindowInfo(window: own, frame: OneWindow.shown.frame, title: "A")
        let catalog = SystemServices(clock: FakeClock(), server: ListedWindows(listed: [listed]), accessibility: accessibility).catalog
        #expect(try await within { try await catalog.watch(own) } == .watching)
        let lookup = LiveWindowLookup(catalog: catalog)
        #expect(try lookup.facts(of: own)?.mayBeClosed == false && !lookup.isCloseReported(own))
        let report = try #require(accessibility.closed.withLock { $0 })
        report()
        let after = try #require(try lookup.facts(of: own))
        #expect(after.mayBeClosed && after.isOnScreen && lookup.isCloseReported(own))
    }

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
