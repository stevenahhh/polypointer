import ApplicationServices
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Testing
@testable import SystemKit

/// AppKit answers accessibility calls into the own process on the thread of the caller.
struct OwnProcessTests {
    private let accessibility = LiveAccessibility()
    private let own = getpid()

    private func isRefused<T>(_ call: () throws -> T) -> Bool {
        do {
            _ = try call()
            return false
        } catch { return error as? AXFailure == .ownProcess }
    }

    @Test func ownProcessIsNeverAsked() {
        let window = AXWindow(element: AXElement(AXUIElementCreateApplication(own)), title: nil, frame: .zero)
        #expect(isRefused { try accessibility.windows(pid: own) })
        #expect(isRefused { try accessibility.focusedWindow(pid: own) })
        #expect(isRefused { try accessibility.tabBars(of: window) })
        #expect(isRefused { try accessibility.observeFocus(pid: own) {} })
        #expect(isRefused { try accessibility.observeLayout(pid: own) {} })
        #expect(isRefused { try accessibility.observeClose(of: window, pid: own) {} })
        #expect(!accessibility.isPutAway(window, pid: own))
    }

    /// With the own app in front, only its windows are unknown, and a busy main thread holds up nobody.
    @Test func focusInTheOwnAppIsUnknownWithoutWaitingForTheMainThread() async throws {
        let clock = FakeClock(), entered = OneShot<Void>(), release = DispatchSemaphore(value: 0)
        let services = SystemServices(clock: clock, server: FakeWindowServer([]), accessibility: accessibility)
        defer { release.signal() }
        DispatchQueue.main.async {
            entered.settle(())
            release.wait()
        }
        try await within { await entered.wait() }

        services.focus.appActivated(own)
        try await clock.waitForSleeper(in: HumanFocusMonitor.retryDelays[0])
        let focus = services.focus.trail(since: nil).current
        #expect(focus == .unknown(frontApp: own))
        #expect(Proximity(target: WindowRef(pid: own, windowID: 1), humanFocus: focus) == nil)
        #expect(Proximity(target: Fixture.a, humanFocus: focus) == .otherApp)
    }
}
