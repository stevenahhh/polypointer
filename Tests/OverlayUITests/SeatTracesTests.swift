import SeatCore
import Testing
@testable import OverlayUI

struct SeatTracesTests {
    private let seat = Fixture.seat(0)
    private let target = Target.point(WindowPoint(x: 1, y: 1))

    private func board(_ events: [CursorEvent], skipping lost: Set<Int> = []) -> SeatBoard {
        var truth = EngineTruth()
        var traces = SeatTraces()
        for (index, event) in events.enumerated() {
            let update = truth.apply(event)
            if !lost.contains(index) { traces.apply(update) }
        }
        return SeatBoard(snapshot: truth.snapshot, traces: traces)
    }

    @Test func resultsAndTargetsComeFromTheEvents() {
        let acting = Fixture.acting(seat, target)
        #expect(board([.opened(seat), acting]).seats == [.init(id: seat, lease: Fixture.window, activity: .acting(.click), target: target)])
        let done = CursorEvent.finished(Fixture.receipt(seat, .refused(.busy)))
        #expect(board([.opened(seat), acting, done]).seats == [.init(id: seat, lease: Fixture.window, activity: .refused(.busy), target: target)])
        #expect(board([.opened(seat), acting, done, Fixture.acting(seat, nil)])[seat]?.target == target)
    }

    @Test func nothingFromBeforeAGapIsShown() {
        let done = CursorEvent.finished(Fixture.receipt(seat, .refused(.busy)))
        let events = [.opened(seat), Fixture.acting(seat, target), done, Fixture.acting(seat, nil), done, .resumed]
        #expect(board(events, skipping: [4])[seat] == .init(id: seat, lease: Fixture.window))
    }

    @Test func aNewLeaseForgetsTheOldTarget() {
        let done = CursorEvent.finished(Fixture.receipt(seat, .refused(.busy)))
        let events = [.opened(seat), Fixture.acting(seat, target), done, .leased(seat, Fixture.otherWindow)]
        #expect(board(events)[seat] == .init(id: seat, lease: Fixture.otherWindow))
        // The snapshot can be ahead of the events.
        #expect(board(events, skipping: [3])[seat]?.target == nil)
    }

    @Test func aLateReceiptDoesNotTouchTheNextSeatInItsSlot() {
        let next = Fixture.seat(0, serial: 9)
        let late = CursorEvent.finished(Fixture.receipt(seat, .refused(.busy)))
        let events = [.opened(seat), .closed(seat), .opened(next), Fixture.acting(next, target), late]
        #expect(board(events).seats == [.init(id: next, lease: Fixture.window, activity: .acting(.click), target: target)])
    }
}
