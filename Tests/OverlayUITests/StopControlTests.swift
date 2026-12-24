import Synchronization
import Testing
@testable import OverlayUI

@MainActor
struct StopControlTests {
    @Test func aStopDuringAResumeIsSentAtOnceAndAgainAfterIt() async throws {
        let calls = Mutex<[String]>([])
        let resumeEntered = Counter()
        let release = Counter()
        let control = StopControl(
            stopEpoch: { 0 },
            beginStop: { _ in
                calls.withLock { $0.append("stop") }
                return Task {}
            },
            resumeAll: {
                resumeEntered.add()
                try? await release.wait()
                calls.withLock { $0.append("resume") }
            }
        )
        control.resume(decidedAfter: control.mark)
        try await resumeEntered.wait()
        let stop = control.stop()
        // Before anything else has a turn.
        #expect(calls.withLock { $0 } == ["stop"])
        release.add()
        try await within { await stop.value }
        #expect(calls.withLock { $0 } == ["stop", "resume", "stop"])
    }

    @Test func aResumeThatHasNotStartedIsDroppedByAStop() async throws {
        let resumed = Counter()
        let control = StopControl(stopEpoch: { 0 }, beginStop: { _ in Task {} }, resumeAll: { resumed.add() })
        let resume = control.resume(decidedAfter: control.mark)
        let stop = control.stop()
        try await within { await resume.value }
        try await within { await stop.value }
        #expect(resumed.count == 0)
    }

    @Test func aResumeDecidedBeforeAStopIsDroppedEvenIfItIsSentLater() async throws {
        let resumed = Counter()
        let control = StopControl(stopEpoch: { 0 }, beginStop: { _ in Task {} }, resumeAll: { resumed.add() })
        let mark = control.mark
        control.stop()
        try await within { await control.resume(decidedAfter: mark).value }
        #expect(resumed.count == 0)
        let later = control.mark
        #expect(control.noteStops(epoch: 2))
        try await within { await control.resume(decidedAfter: later).value }
        #expect(resumed.count == 0)
    }

    @Test func aResumeWaitsForAnEarlierStopAndANewStopWaitsForNothing() async throws {
        let calls = Mutex<[String]>([])
        let entered = Counter()
        let release = Counter()
        let control = StopControl(
            stopEpoch: { 0 },
            beginStop: { _ in
                entered.add()
                return Task {
                    try? await release.wait()
                    calls.withLock { $0.append("stop") }
                }
            },
            resumeAll: { @MainActor in calls.withLock { $0.append("resume") } }
        )
        control.stop()
        control.stop()
        #expect(entered.count == 2)
        let resume = control.resume(decidedAfter: control.mark)
        // Queued behind the resume on this actor, so the resume has had its turn when this ends.
        try await within { await Task { @MainActor in }.value }
        #expect(calls.withLock { $0 }.isEmpty)
        release.add()
        try await within { await resume.value }
        #expect(calls.withLock { $0 } == ["stop", "stop", "resume"])
    }
}
