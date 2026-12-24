import Testing
@testable import OverlayUI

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
