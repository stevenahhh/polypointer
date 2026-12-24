import CoreGraphics
import Dispatch
@_spi(PermitMint) import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Testing
@testable import CaptureDriver

struct PendingLimitTests {
    private typealias Hung = Task<(error: CaptureError?, ended: Signal), Never>

    /// Places come back one after another, so a refused capture starts again.
    private func startWhenFree(_ rig: Rig, _ window: WindowRef, by seat: SeatID? = nil) -> Hung {
        Task {
            for _ in 0..<100_000 {
                let ended = Signal()
                let capture = rig.start(window, by: seat, ended: ended)
                let error = await withTaskCancellationHandler { await capture.value.error } onCancel: { capture.cancel() }
                if error != .overloaded { return (error, ended) }
                await Task.yield()
            }
            return (.overloaded, Signal())
        }
    }

    /// Returns once all of them are in `step`, whose answer comes with `release`.
    private func hang(_ rig: Rig, _ windows: [WindowRef], in step: Step, until release: Signal) async throws -> [Hung] {
        let entered = Signal(), arrivals = Arrivals(windows.count, entered)
        rig.desk.during(step) {
            arrivals.arrive()
            await release.wait()
        }
        let hung = windows.map { startWhenFree(rig, $0) }
        try await within { await entered.wait() }
        return hung
    }

    private func cancel(_ hung: [Hung]) async throws {
        for capture in hung { capture.cancel() }
        for capture in hung { #expect(try await within { await capture.value.error } == .cancelled) }
    }

    private func rig(with count: Int) -> (Rig, [WindowRef]) {
        let rig = Rig(Desk(size: CGSize(width: 40, height: 30)))
        let windows = (0..<count).map { WindowRef(pid: Desk.window.pid, windowID: UInt32(100 + $0)) }
        rig.desk.set { state in
            for window in windows { state.facts[window] = state.facts[Desk.window] }
            state.listed = windows + [Desk.window]
        }
        return (rig, windows)
    }

    private func show(_ windows: [WindowRef], _ isOnScreen: Bool, on rig: Rig) {
        let facts = WindowFacts(size: CGSize(width: 40, height: 30), isOnScreen: isOnScreen, process: Desk.process)
        rig.desk.set { state in for window in windows { state.facts[window] = facts } }
    }

    /// Its window is off screen only while the list is on the way.
    @Test func aCaptureWhoseWindowComesBackCountsAgain() async throws {
        let (rig, windows) = rig(with: 2 * WindowCapture.maxPending)
        let (list, otherLists, picture, otherPictures) = (Signal(), Signal(), Signal(), Signal())
        defer { for signal in [list, otherLists, picture, otherPictures] { signal.fire() } }
        let back = try await hang(rig, [windows[0]], in: .listing, until: list)[0]
        show([windows[0]], false, on: rig)
        // The last of these gets a place only when the first capture has given up its own.
        let passing = try await hang(rig, Array(windows[1...WindowCapture.maxPending]), in: .listing, until: otherLists)
        try await cancel(passing)
        otherLists.fire()
        for capture in passing { try await within { await capture.value.ended.wait() } }

        show([windows[0]], true, on: rig)
        let entered = Signal()
        rig.desk.during(.imaging) {
            entered.fire()
            await picture.wait()
        }
        list.fire()
        try await within { await entered.wait() }
        let rest = try await hang(rig, Array(windows[(WindowCapture.maxPending + 1)...]), in: .imaging, until: otherPictures)
        #expect(try await rig.error() == .overloaded)
        picture.fire()
        #expect(try await within { await back.value.error } == nil)
        try await cancel(rest)
    }

    @Test func capturesThatComeBackToNoFreePlaceEnd() async throws {
        let count = 4
        let (rig, windows) = rig(with: count + WindowCapture.maxPending)
        let (list, otherLists, gate) = (Signal(), Signal(), DispatchSemaphore(value: 0))
        defer {
            for signal in [list, otherLists] { signal.fire() }
            for _ in windows { gate.signal() }
        }
        let first = Array(windows[..<count]), listed = Signal(), lists = Arrivals(count, listed)
        rig.desk.during(.listing) {
            lists.arrive()
            await list.wait()
        }
        let back = first.map { rig.start($0) }
        try await within { await listed.wait() }
        show(first, false, on: rig)
        let others = try await hang(rig, Array(windows[count...]), in: .listing, until: otherLists)

        show(first, true, on: rig)
        let blocked = Signal(), arrivals = Arrivals(WindowCapture.maxPending, blocked)
        rig.desk.during(.imaging) {
            arrivals.arrive()
            gate.wait()
        }
        list.fire()
        for capture in back { #expect(try await within { await capture.value }.error == .overloaded) }
        otherLists.fire()
        try await within { await blocked.wait() }
        #expect(rig.desk.get(\.captured).count == WindowCapture.maxPending)
        try await cancel(others)
    }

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
            let hung = windows.map { window in
                startWhenFree(rig, window, by: first)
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
        try await capture(Desk.window, by: first) { $0 == .usedUp }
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

    /// The call itself does not return, so its thread is not free, although the window is gone.
    @Test func aCallThatBlocksItsThreadKeepsItsPlace() async throws {
        let count = WindowCapture.maxPending - 1
        let (rig, windows) = rig(with: count + 3)
        let gate = DispatchSemaphore(value: 0), release = Signal()
        defer {
            release.fire()
            for _ in 0..<count { gate.signal() }
        }
        let entered = Signal(), arrivals = Arrivals(count, entered)
        rig.desk.during(.imaging) {
            arrivals.arrive()
            gate.wait()
        }
        let blocked = windows[..<count].map { rig.start($0) }
        try await within { await entered.wait() }
        rig.desk.set { state in
            state.syncHooks = [:]
            for window in windows[..<count] { state.facts[window] = nil }
        }
        for capture in blocked { capture.cancel() }
        for capture in blocked { #expect(try await within { await capture.value }.error == .cancelled) }

        // Each of these gives its place back, which takes a look at all windows. The second look begins after
        // the first one is over.
        for window in windows[count..<count + 2] {
            let hung = try await hang(rig, [window], in: .imaging, until: release)
            rig.desk.set { state in
                state.facts[window] = nil
                state.hooks = [:]
            }
            try await cancel(hung)
            #expect(try await within { await startWhenFree(rig, Desk.window).value.error } == nil)
        }
        let last = try await hang(rig, [windows[count + 2]], in: .imaging, until: release)
        #expect(try await rig.error() == .overloaded)
        try await cancel(last)
    }

    /// One round more than there are places in total.
    @Test func aCaptureThatEndedNoLongerCounts() async throws {
        let rig = Rig(Desk(size: CGSize(width: 40, height: 30)))
        for _ in 0...WindowCapture.maxPending { _ = try await rig.result().get() }
        rig.desk.set { $0.imageError = CaptureError.unavailable }
        for _ in 0...WindowCapture.maxPending { #expect(try await rig.error() == .unavailable) }
    }
}
