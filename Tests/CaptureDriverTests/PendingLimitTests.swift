import CoreGraphics
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Testing
@testable import CaptureDriver

struct PendingLimitTests {
    @Test func twoCapturesOfOneWindowRunAtOnceAndAThirdIsRefused() async throws {
        let rig = Rig()
        let both = [Signal(), Signal()]
        let release = Signal()
        rig.desk.during(.imaging) { [desk = rig.desk] in
            both[min(desk.get(\.captured).count, 2) - 1].fire()
            await release.wait()
        }
        let first = rig.start()
        try await within { await both[0].wait() }
        let second = rig.start()
        try await within { await both[1].wait() }
        #expect(try await rig.error() == .busy)
        release.fire()
        _ = try await within { await first.value }.get()
        _ = try await within { await second.value }.get()
    }

    /// Each capture asks for the lease four times, the last time after everything else.
    @Test(arguments: [false, true], [false, true])
    func capturesGivenUpOnCountUntilTheyReturn(duringLastQuestion: Bool, isCancelled: Bool) async throws {
        let rig = Rig()
        let release = Signal()
        defer { release.fire() }
        let ends = (0..<WindowCapture.maxPendingPerWindow).map { _ in Signal() }
        for (index, ended) in ends.enumerated() {
            let entered = Signal()
            rig.desk.during(duringLastQuestion ? .leaseQuestion(4 * (index + 1)) : .imaging) {
                entered.fire()
                await release.wait()
            }
            let hung = rig.start(ended: ended)
            try await within { await entered.wait() }
            if isCancelled { hung.cancel() } else { rig.clock.advance(by: timeout) }
            #expect(try await within { await hung.value }.error == (isCancelled ? .cancelled : .deadline))
        }
        #expect(try await rig.error() == .busy)
        rig.desk.set { $0.hooks = [:] }
        _ = try await rig.result(Desk.neighbor).get()

        release.fire()
        for ended in ends { try await within { await ended.wait() } }
        _ = try await rig.result().get()
    }

    /// Four windows hang twice, then eight more hang once. All of it happens twice, which needs every
    /// place of the first round again.
    @Test func hungWindowsAreLimitedInTotalAndLeavePlacesForOthers() async throws {
        let rig = Rig()
        let windows = (1...13).map { WindowRef(pid: Desk.window.pid, windowID: UInt32(100 + $0)) }
        rig.desk.set { state in
            for window in windows { state.facts[window] = state.facts[Desk.window] }
            state.listed = windows
        }
        for _ in 0..<2 {
            let release = Signal()
            defer { release.fire() }
            var ends: [Signal] = []
            func hang(_ targets: [WindowRef]) async throws {
                let entered = Signal()
                let arrivals = Arrivals(targets.count, entered)
                rig.desk.during(.imaging) {
                    arrivals.arrive()
                    await release.wait()
                }
                let hung = targets.map { window in
                    ends.append(Signal())
                    return rig.start(window, ended: ends[ends.count - 1])
                }
                try await within { await entered.wait() }
                rig.clock.advance(by: timeout)
                for capture in hung { #expect(try await within { await capture.value }.error == .deadline) }
                rig.desk.set { $0.hooks = [:] }
            }

            try await hang(Array(windows[0..<4] + windows[0..<4]))
            _ = try await rig.result(windows[12]).get()
            try await hang(Array(windows[4..<5]))
            #expect(try await rig.error(windows[4]) == .busy)
            _ = try await rig.result(windows[12]).get()
            try await hang(Array(windows[5..<12]))
            #expect(try await rig.error(windows[12]) == .overloaded)
            #expect(try await rig.error(windows[11]) == .busy)

            release.fire()
            for ended in ends { try await within { await ended.wait() } }
            _ = try await rig.result(windows[12]).get()
        }
    }

    /// One round more than there are places in total.
    @Test func aCaptureThatEndedNoLongerCounts() async throws {
        let rig = Rig(Desk(size: CGSize(width: 40, height: 30)))
        for _ in 0...WindowCapture.maxPending { _ = try await rig.result().get() }
        rig.desk.set { $0.imageError = CaptureError.unavailable }
        for _ in 0...WindowCapture.maxPending { #expect(try await rig.error() == .unavailable) }
    }
}
