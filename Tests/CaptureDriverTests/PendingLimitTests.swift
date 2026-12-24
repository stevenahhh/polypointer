import CoreGraphics
@_spi(PermitMint) import SeatCore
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

    /// Windows of the first agent close during the picture call, which is never answered. That costs the second
    /// agent nothing, and the first one only when it happens again and again.
    @Test func callsOfClosedWindowsTakeNoPlaceFromOthers() async throws {
        let rig = Rig(Desk(size: CGSize(width: 40, height: 30)))
        let (first, second) = (SeatID(slot: 0, serial: 1), SeatID(slot: 1, serial: 2))
        let release = Signal()
        defer { release.fire() }
        var ends: [Signal] = []

        func close(_ count: Int) async throws {
            let windows = (0..<count).map { WindowRef(pid: Desk.window.pid, windowID: UInt32(100 + ends.count + $0)) }
            let entered = Signal(), arrivals = Arrivals(count, entered)
            rig.desk.set { state in
                for window in windows { state.facts[window] = state.facts[Desk.window] }
                state.listed = windows + [Desk.window, Desk.neighbor]
            }
            rig.desk.during(.imaging) {
                arrivals.arrive()
                await release.wait()
            }
            // The places of the round before come back one after another, so a refused capture starts again.
            let hung = windows.map { window in
                Task { () -> (error: CaptureError?, ended: Signal) in
                    for _ in 0..<100_000 {
                        let ended = Signal()
                        let capture = rig.start(window, by: first, ended: ended)
                        let error = await withTaskCancellationHandler { await capture.value.error } onCancel: { capture.cancel() }
                        if error != .overloaded { return (error, ended) }
                        await Task.yield()
                    }
                    return (.overloaded, Signal())
                }
            }
            try await within { await entered.wait() }
            rig.desk.set { state in
                for window in windows { state.facts[window] = nil }
                state.hooks = [:]
            }
            // As the session does when the lease ends.
            for capture in hung { capture.cancel() }
            for capture in hung {
                let (error, ended) = try await within { await capture.value }
                #expect(error == .cancelled)
                ends.append(ended)
            }
        }
        /// The places come back a moment later.
        func capture(_ window: WindowRef, by seat: SeatID, until isWanted: @escaping @Sendable (CaptureError?) -> Bool) async throws {
            try await within { while await !isWanted(rig.start(window, by: seat).value.error) { await Task.yield() } }
        }

        try await close(WindowCapture.maxPending)
        try await capture(Desk.neighbor, by: second) { $0 == nil }
        try await capture(Desk.window, by: first) { $0 == nil }
        while ends.count < WindowCapture.maxClosedPerSeat {
            try await close(WindowCapture.maxPending / 2)
            // Two at once of one window need more than half of the places free.
            try await capture(Desk.neighbor, by: second) { $0 == nil }
        }
        try await capture(Desk.window, by: first) { $0 == .overloaded }
        _ = try await rig.result(Desk.neighbor, by: second).get()

        release.fire()
        for ended in ends { try await within { await ended.wait() } }
        _ = try await rig.result(Desk.window, by: first).get()
    }

    /// The window is open when its capture is given up on, and closes later.
    @Test func aWindowThatClosesLaterGivesItsPlaceBackToo() async throws {
        let rig = Rig()
        let windows = (0..<WindowCapture.maxPending).map { WindowRef(pid: Desk.window.pid, windowID: UInt32(100 + $0)) }
        rig.desk.set { state in
            for window in windows { state.facts[window] = state.facts[Desk.window] }
            state.listed = windows + [Desk.window]
        }
        let entered = Signal(), release = Signal(), arrivals = Arrivals(windows.count, entered)
        defer { release.fire() }
        rig.desk.during(.imaging) {
            arrivals.arrive()
            await release.wait()
        }
        let hung = windows.map { rig.start($0) }
        try await within { await entered.wait() }
        for capture in hung { capture.cancel() }
        for capture in hung { #expect(try await within { await capture.value }.error == .cancelled) }
        #expect(try await rig.error() == .overloaded)
        rig.desk.set { state in
            for window in windows { state.facts[window] = nil }
            state.hooks = [:]
        }
        try await within { while await rig.start().value.error == .overloaded { await Task.yield() } }
    }

    /// One round more than there are places in total.
    @Test func aCaptureThatEndedNoLongerCounts() async throws {
        let rig = Rig(Desk(size: CGSize(width: 40, height: 30)))
        for _ in 0...WindowCapture.maxPending { _ = try await rig.result().get() }
        rig.desk.set { $0.imageError = CaptureError.unavailable }
        for _ in 0...WindowCapture.maxPending { #expect(try await rig.error() == .unavailable) }
    }
}
