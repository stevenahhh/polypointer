import SeatCore
import SeatEngine
import Synchronization
import Testing
@testable import OverlayUI

/// Holds callers while it is closed.
private final class Gate: Sendable {
    private let state = Mutex<(isOpen: Bool, waiters: [CheckedContinuation<Void, Never>])>((true, []))

    func close() { state.withLock { $0.isOpen = false } }

    func open() {
        let waiters = state.withLock { state in
            state.isOpen = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func pass() async {
        await withCheckedContinuation { continuation in
            let isOpen = state.withLock { state in
                if !state.isOpen { state.waiters.append(continuation) }
                return state.isOpen
            }
            if isOpen { continuation.resume() }
        }
    }
}

/// Posts one event, waits at `action`, then succeeds or fails. Its release waits at `release`.
private final class GatedBackend: InputBackend {
    let kind = BackendKind.cdp
    let started = Counter()
    let releaseEntered = Counter()
    let action = Gate()
    let release = Gate()
    let fails = Mutex(false)

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        try permit.authorize()
        started.add()
        await action.pass()
        if fails.withLock({ $0 }) { throw .dispatchedUnverified(Observation("no answer")) }
        return Delivery(proof: .verified(Observation("clicked")), guardReport: .clean)
    }

    func releaseAll(seat: SeatID) async {
        releaseEntered.add()
        await release.pass()
    }
}

private struct SafeRisk: RiskClassifier {
    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment { RiskAssessment(level: .safe) }
}

/// The real engine.
private struct Rig: Sendable {
    let clock = FakeClock()
    let backend = GatedBackend()
    let host: SeatHost

    init() throws {
        host = SeatHost(backends: [backend], humanFocus: NoFocus(), denyList: try .bundled(), clock: clock, classifier: SafeRisk())
    }

    func open() async throws -> SeatID { try await host.engine.openSeat() }

    func lease(_ seat: SeatID, _ window: SeatCore.WindowRef = Fixture.window) async throws {
        try await host.engine.lease(LeaseCandidate(window: window, bundleIdentifier: "com.example.editor"), for: seat)
    }

    func start(_ seat: SeatID) -> Task<ActionReceipt, Never> {
        Task { await host.engine.perform(.click(.point(WindowPoint(x: 1, y: 1))), seat: seat) }
    }

    /// Runs `operation` while time passes, so nothing in it waits for a deadline forever.
    func passingTime(_ operation: @escaping @Sendable () async -> Void) async throws {
        let done = Counter()
        let task = Task {
            await operation()
            done.add()
        }
        try await within {
            while done.count == 0 {
                clock.advance(by: .milliseconds(500))
                await Task.yield()
            }
            await task.value
        }
    }

    /// More events than the engine keeps for a slow reader, from a seat it does not know.
    func flood() async throws {
        try await within {
            for _ in 0..<300 { _ = await start(Fixture.seat(7)).value }
        }
    }
}

/// The engine with another event stream than its own.
private struct OtherStream: SeatControl {
    let host: SeatHost
    let updates: AsyncStream<CursorUpdate>

    func stopAll() async { await host.stopAll() }
    func resume() async { await host.resume() }
    func snapshot() async -> EngineSnapshot { await host.snapshot() }
    func cursorEvents() -> AsyncStream<CursorUpdate> { updates }
}

/// Everything the watch shows, in order.
private final class Shown: Sendable {
    let watch: EngineWatch
    private let states: AsyncStream<SeatBoard>

    init(_ control: any SeatControl, clock: any EngineClock = InstantClock()) {
        let (states, show) = AsyncStream<SeatBoard>.makeStream()
        self.states = states
        watch = EngineWatch(control: control, clock: clock)
        watch.start { show.yield($0) }
    }

    deinit { watch.stop() }

    func first(where condition: @escaping @Sendable (SeatBoard) -> Bool = { _ in true }) async throws -> SeatBoard {
        let states = states
        return try #require(try await within { await states.first(where: condition) })
    }
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

struct SnapshotPaceTests {
    @Test func changesDuringAPauseAskOnceAtItsEnd() {
        var pace = SnapshotPace()
        let before = pace.change()
        let round = pace.begin()
        let during = [pace.change(), pace.change()]
        let atEnd = pace.end(round)
        let quietEnd = pace.end(pace.begin())
        let after = pace.change()
        #expect(before && atEnd && after)
        #expect(during == [false, false])
        #expect(!quietEnd)
    }

    @Test func theEndOfAnOldPauseDoesNotEndANewerOne() {
        var pace = SnapshotPace()
        let old = pace.begin()
        let new = pace.begin()
        let asks = [pace.change(), pace.end(old), pace.change(), pace.end(new)]
        #expect(asks == [false, false, false, true])
    }
}

struct EngineWatchTests {
    enum Lost: CaseIterable { case opened, closed, leased, acting, finished, stopped, resumed, inputStuck }

    /// The engine itself drops the event, because nobody reads the stream while 300 others follow.
    @Test(arguments: Lost.allCases)
    func theStateIsRightAfterTheEventWasLost(lost: Lost) async throws {
        let rig = try Rig()
        let host = rig.host
        defer {
            rig.backend.action.open()
            rig.backend.release.open()
        }
        var seat = Fixture.seat(0)
        var action: Task<ActionReceipt, Never>?
        if ![.opened, .stopped, .resumed].contains(lost) { seat = try await rig.open() }
        if [.acting, .finished, .inputStuck].contains(lost) { try await rig.lease(seat) }
        if lost == .resumed { await host.stopAll() }
        if [.acting, .finished, .inputStuck].contains(lost) { rig.backend.action.close() }
        if [.finished, .inputStuck].contains(lost) {
            action = rig.start(seat)
            try await rig.backend.started.wait()
        }

        let updates = host.cursorEvents()
        let probe = host.cursorEvents()
        switch lost {
        case .opened: seat = try await rig.open()
        case .closed: _ = await host.engine.closeSeat(seat)
        case .leased: try await rig.lease(seat)
        case .acting:
            action = rig.start(seat)
            try await rig.backend.started.wait()
        case .finished:
            rig.backend.action.open()
            _ = try await within { [action] in await action?.value }
        case .stopped: await host.stopAll()
        case .resumed: await host.resume()
        case .inputStuck:
            rig.backend.release.close()
            let closing = seat
            try await rig.passingTime { _ = await host.engine.closeSeat(closing) }
            _ = try await within { [action] in await action?.value }
        }
        let changed = await host.snapshot().position
        try await rig.flood()
        let oldest = try #require(try await within { await probe.first { _ in true } })
        #expect(oldest.position > changed, "the event was not lost")

        let truth = await host.snapshot()
        let shown = try await Shown(OtherStream(host: host, updates: updates)).first()
        #expect(shown.snapshot == truth)
        switch lost {
        case .opened: #expect(shown.seats == [.init(id: seat)])
        case .closed: #expect(shown.seats.isEmpty)
        case .leased, .finished: #expect(shown.seats == [.init(id: seat, lease: Fixture.window)])
        case .acting: #expect(shown.seats == [.init(id: seat, lease: Fixture.window, activity: .acting(.click))])
        case .stopped: #expect(shown.snapshot?.isStopped == true)
        case .resumed: #expect(shown.snapshot?.isStopped == false)
        case .inputStuck: #expect(shown.snapshot?.stuckInput == [Fixture.window: [.cdp]])
        }
    }

    /// Stuck input in a window that stays leased has no event of its own, neither when it appears
    /// nor when it ends.
    @Test func silentStuckInputAppearsWithTheReceiptAndEndsWhenTheMenuOpens() async throws {
        let rig = try Rig()
        let host = rig.host
        defer { rig.backend.release.open() }
        let seat = try await rig.open()
        try await rig.lease(seat)
        let shown = Shown(host)
        rig.backend.fails.withLock { $0 = true }
        rig.backend.release.close()
        try await rig.passingTime { _ = await rig.start(seat).value }
        let stuck = try await shown.first { $0.snapshot?.stuckInput.isEmpty == false }
        #expect(stuck.snapshot?.stuckInput == [Fixture.window: [.cdp]])
        #expect(stuck[seat]?.lease == Fixture.window)

        let before = await host.snapshot().position
        rig.backend.release.open()
        try await within { while await !host.snapshot().stuckInput.isEmpty { await Task.yield() } }
        #expect(await host.snapshot().position == before, "the end had an event")
        shown.watch.refresh()
        _ = try await shown.first { $0.snapshot?.stuckInput.isEmpty == true }
    }

    /// The clock stands still, so whatever is shown did not wait for the pause.
    @Test func aBurstSharesSnapshotsAndAStopDoesNotWait() async throws {
        let control = FakeControl()
        let clock = FakeClock()
        let shown = Shown(control, clock: clock)
        _ = try await shown.first()
        #expect(shown.watch.liveTimers == 1)
        for slot in 0..<1000 { control.emit(.opened(Fixture.seat(slot % 4, serial: UInt64(slot % 4) + 1))) }
        control.emit(.stopped(epoch: 1))
        let stopped = try await shown.first()
        #expect(stopped.snapshot == control.truth)
        #expect(control.asked.count == 2)

        control.emit(.closed(Fixture.seat(0)))
        clock.advance(by: EngineWatch.pause)
        #expect(try await shown.first().snapshot == control.truth)
        #expect(control.asked.count == 3)
        clock.advance(by: EngineWatch.pause)
        try await within { while shown.watch.liveTimers > 0 { await Task.yield() } }
        #expect(control.asked.count == 3)
    }

    /// After random work with random losses, the next event that arrives makes the view equal to
    /// the engine, without any other request.
    @Test(arguments: 0..<12)
    func theViewEqualsTheEngineAfterRandomLosses(seed: UInt64) async throws {
        let rig = try Rig()
        let host = rig.host
        let backend = rig.backend
        defer {
            backend.action.open()
            backend.release.open()
        }
        let keepFrom = Mutex(UInt64.max)
        let lost = Counter()
        let (updates, pass) = AsyncStream<CursorUpdate>.makeStream()
        let source = host.cursorEvents()
        let pump = Task.detached {
            for await update in source {
                var chance = SplitMix(state: seed &* 7919 &+ update.position)
                if update.position < keepFrom.withLock({ $0 }), chance.next() % 100 < 40 { lost.add() } else { pass.yield(update) }
            }
        }
        defer { pump.cancel() }
        let shown = Shown(OtherStream(host: host, updates: updates))

        var random = SplitMix(state: seed)
        var actions: [Task<ActionReceipt, Never>] = []
        let windows = (10..<14).map { SeatCore.WindowRef(pid: 200, windowID: $0) }
        for _ in 0..<300 {
            let seat = await host.snapshot().seats.randomElement(using: &random)?.id
            let window = windows.randomElement(using: &random) ?? Fixture.window
            switch random.next() % 10 {
            case 0, 1: _ = try? await rig.open()
            case 2: if let seat { try await rig.passingTime { _ = await host.engine.closeSeat(seat) } }
            case 3, 4: if let seat { try? await rig.lease(seat, window) }
            case 5: await random.next() % 4 == 0 ? host.stopAll() : host.resume()
            case 6: await host.engine.windowClosed(window)
            case 7:
                backend.fails.withLock { $0.toggle() }
                backend.release.close()
            case 8:
                backend.release.open()
                try await noLeasedWindowIsStuck(host)
            default:
                guard let seat else { continue }
                if random.next() % 3 == 0 {
                    // Runs on until something stops it, and the engine shows it meanwhile.
                    backend.action.close()
                    let before = backend.started.count
                    let ended = Counter()
                    actions.append(Task {
                        let receipt = await rig.start(seat).value
                        ended.add()
                        return receipt
                    })
                    try await within { while backend.started.count == before, ended.count == 0 { await Task.yield() } }
                } else {
                    backend.action.open()
                    try await rig.passingTime { _ = await rig.start(seat).value }
                }
            }
        }
        // Let everything end that would still change the engine by itself.
        backend.action.open()
        backend.release.open()
        try await rig.passingTime { [actions] in for action in actions { _ = await action.value } }
        try await noLeasedWindowIsStuck(host)

        let endsInAnAction = seed % 2 == 1
        if endsInAnAction {
            await host.resume()
            let seat = if let open = await host.snapshot().seats.first?.id { open } else { try await rig.open() }
            // The random work may have left every window of its own held or stuck.
            try await rig.lease(seat, SeatCore.WindowRef(pid: 200, windowID: 99))
            backend.action.close()
            keepFrom.withLock { $0 = 0 }
            let before = backend.started.count
            actions.append(rig.start(seat))
            try await backend.started.wait(for: before + 1)
        } else {
            keepFrom.withLock { $0 = 0 }
            if await host.snapshot().isStopped { await host.resume() } else { await host.stopAll() }
        }
        let truth = await host.snapshot()
        #expect(truth.seats.contains { $0.runningAction != nil } == endsInAnAction)
        let view = try await shown.first { $0.snapshot == truth }
        #expect(view.seats.map(\.lease) == truth.seats.map(\.lease))
        #expect(lost.count > 0)
    }

    /// A release that returns late frees the window its seat still holds, without an event.
    private func noLeasedWindowIsStuck(_ host: SeatHost) async throws {
        try await within {
            while true {
                let now = await host.snapshot()
                if now.seats.allSatisfy({ $0.lease.flatMap { now.stuckInput[$0] } == nil }) { return }
                await Task.yield()
            }
        }
    }
}
