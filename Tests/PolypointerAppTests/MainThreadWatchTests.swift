import Foundation
import Synchronization
import Testing
@testable import OverlayUI
@testable import PolypointerApp

@MainActor
@Suite struct MainThreadWatchTests {
    /// The number of pauses decides and not how long they took, so sleep or a debugger adds one at most.
    @Test(arguments: [(MainThreadWatch.patience - 1, 0), (MainThreadWatch.patience, 1), (MainThreadWatch.patience * 3, 1)])
    func aHangIsToldOnceAfterEnoughPauses(_ unanswered: Int, _ expected: Int) {
        let left = Shared(0), hangs = Shared(0)
        let watch = MainThreadWatch(
            ask: { _ in left.set(unanswered) },
            wait: { _, limit in
                guard limit == MainThreadWatch.pause, left.value > 0 else { return true }
                left.set(left.value - 1)
                return false
            },
            onHang: { hangs.set(hangs.value + 1) })
        watch.askOnce()
        #expect(hangs.value == expected)
        // The pauses of one question do not count for the next.
        watch.askOnce()
        #expect(hangs.value == expected * 2)
    }

    /// App Nap would let the watch notice a hang after 2 to 3 s instead of 1 s. Nobody acts without an agent.
    @Test func appNapIsKeptAwayOnlyWhileAgentsAreConnected() {
        let begun = Shared(0), ended = Shared(0)
        let activity = MainThreadWatch.Activity(
            begin: { begun.set(begun.value + 1); return NSObject() }, end: { _ in ended.set(ended.value + 1) })
        let watch = MainThreadWatch(wait: { _, _ in true }, activity: activity, onHang: {})
        watch.agents(areConnected: false)
        watch.agents(areConnected: true)
        watch.agents(areConnected: true)
        #expect((begun.value, ended.value) == (1, 0))
        watch.agents(areConnected: false)
        watch.agents(areConnected: false)
        #expect((begun.value, ended.value) == (1, 1))
        watch.agents(areConnected: true)
        watch.end()
        #expect((begun.value, ended.value) == (2, 2))
    }

    /// The real run loop and real pauses, while the person opens the menu again and again.
    @Test func tenThousandOrdinaryRoundsStopNobody() async throws {
        let rounds = Atomic(0), hangs = Atomic(0), harness = try TestApp()
        try await harness.start()
        let menu = try #require(harness.overlay.menu.menu.items[0].menu)
        let watch = MainThreadWatch(
            ask: {
                rounds.add(1, ordering: .relaxed)
                MainThreadWatch.askRunLoop($0)
            },
            wait: { $1 == MainThreadWatch.rest || $0.wait(timeout: .now() + $1 / .seconds(1)) == .success },
            onHang: { hangs.add(1, ordering: .relaxed) })
        watch.start()
        while rounds.load(ordering: .relaxed) < 10_000 {
            menu.delegate?.menuNeedsUpdate?(menu)
            await Task.yield()
        }
        watch.end()
        #expect(hangs.load(ordering: .relaxed) == 0)
        await harness.stop()
    }
}
