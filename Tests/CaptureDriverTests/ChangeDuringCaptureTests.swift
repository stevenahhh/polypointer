import CoreGraphics
import Foundation
import Testing
@testable import CaptureDriver
@testable import SystemKit

struct ChangeDuringCaptureTests {
    enum Change: CaseIterable {
        case closed, processReplaced, leaseEnded, resized, hidden

        var expected: CaptureError {
            switch self {
            case .closed, .processReplaced, .leaseEnded: .leaseLost
            case .resized: .geometryUncertain
            case .hidden: .notOnScreen
            }
        }

        func apply(to desk: Desk) {
            desk.set { state in
                let size = CGSize(width: 800, height: 600)
                switch self {
                case .closed: state.facts[Desk.window] = nil
                case .processReplaced: state.facts[Desk.window] = WindowFacts(size: size, isOnScreen: true, process: ProcessStart(seconds: 1, microseconds: 1))
                case .leaseEnded: state.isLeased = false
                case .resized:
                    state.facts[Desk.window] = WindowFacts(size: CGSize(width: 801, height: 600), isOnScreen: true, process: Desk.process)
                case .hidden: state.facts[Desk.window] = WindowFacts(size: size, isOnScreen: false, process: Desk.process)
                }
            }
        }
    }

    /// The third lookup comes after the image was taken, the fourth after it was encoded.
    @Test(arguments: Change.allCases, [Step.listing, .lookup(2), .imaging, .lookup(3), .encoding, .lookup(4)])
    func noImageIsReturned(change: Change, step: Step) async throws {
        let rig = Rig()
        rig.desk.during(step) { [desk = rig.desk] in change.apply(to: desk) }
        #expect(try await rig.error() == change.expected)
        let expectedCaptures = step == .listing || step == .lookup(2) ? 0 : 1
        #expect(rig.desk.get(\.captured).count == expectedCaptures)
    }

    /// Every lookup finds the same size, and only the app has reported the change.
    @Test(arguments: [Step.listing, .imaging, .encoding, .lookup(4)])
    func aResizeThatIsTakenBackIsRefusedOnceTheAppReportsIt(step: Step) async throws {
        let rig = Rig()
        rig.desk.during(step) { [desk = rig.desk] in desk.set { $0.facts[Desk.window]?.resizes += 1 } }
        #expect(try await rig.error() == .geometryUncertain)
    }

    /// The window server still lists the window as before.
    @Test(arguments: [Step.lookup(1), .listing, .imaging, .encoding, .lookup(4)])
    func noImageIsReturnedOnceTheAppReportsAClose(step: Step) async throws {
        let rig = Rig()
        rig.desk.during(step) { [desk = rig.desk] in desk.set { $0.facts[Desk.window]?.mayBeClosed = true } }
        #expect(try await rig.error() == .unavailable)
    }

    /// The last look at the window has just found nothing.
    @Test func aCloseReportedAfterTheLastLookStillCounts() async throws {
        let rig = Rig()
        rig.desk.during(.leaseQuestion(4)) { [desk = rig.desk] in desk.set { $0.isCloseReported = true } }
        #expect(try await rig.error() == .unavailable)
    }

    @Test func aResizeBeforeTheCaptureDoesNotMatter() async throws {
        let rig = Rig()
        rig.desk.set { $0.facts[Desk.window]?.resizes = 3 }
        _ = try await rig.result().get()
    }

    /// The lookup before the question still said that all was well.
    @Test(arguments: Change.allCases, [2, 3, 4])
    func aLookupThatGrewOldDuringASlowLeaseQuestionIsMadeAgain(change: Change, question: Int) async throws {
        let rig = Rig()
        rig.desk.during(.leaseQuestion(question)) { [desk = rig.desk, clock = rig.clock] in
            change.apply(to: desk)
            clock.advance(by: .milliseconds(101))
        }
        #expect(try await rig.error() == change.expected)
    }

    /// Both answers said that all was well; the time is read right after them.
    @Test(arguments: Change.allCases)
    func answersThatGrewOldOnTheWayToTheCallerAreAskedForAgain(change: Change) async throws {
        let rig = Rig()
        rig.desk.during(.leaseQuestion(4)) { [desk = rig.desk, clock = rig.clock] in
            clock.duringRead(1) {
                change.apply(to: desk)
                clock.advance(by: .milliseconds(101))
            }
        }
        #expect(try await rig.error() == change.expected)
    }

    @Test func nothingIsDoneAfterWindowAndLeaseWereAskedForLast() async throws {
        let rig = Rig()
        _ = try await rig.result().get()
        #expect(rig.desk.get(\.steps).suffix(3) == [.encoding, .lookup(4), .leaseQuestion(4)])
    }

    @Test(arguments: [Change.closed, .leaseEnded, .hidden])
    func nothingIsAskedOfCaptureKitWhenItHappenedBefore(change: Change) async throws {
        let rig = Rig()
        change.apply(to: rig.desk)
        #expect(try await rig.error() == change.expected)
        #expect(rig.desk.get(\.listings) == 0)
    }

    @Test(arguments: [Step.listing, .imaging])
    func aCloseExplainsTheFailureItCauses(step: Step) async throws {
        let rig = Rig()
        rig.desk.during(step) { [desk = rig.desk] in
            Change.closed.apply(to: desk)
            desk.set {
                $0.listingError = CaptureError.unavailable
                $0.imageError = CaptureError.unavailable
            }
        }
        #expect(try await rig.error() == .leaseLost)
    }

    @Test(arguments: [true, false], [Step.lookup(2), .lookup(3), .lookup(4)])
    func aStartTimeMissingOnOneSideIsNotALostLease(isMissingFirst: Bool, step: Step) async throws {
        let rig = Rig()
        let missing = WindowFacts(size: CGSize(width: 800, height: 600), isOnScreen: true, process: nil)
        let known = WindowFacts(size: missing.size, isOnScreen: true, process: Desk.process)
        rig.desk.set { $0.facts[Desk.window] = isMissingFirst ? missing : known }
        rig.desk.during(step) { [desk = rig.desk] in
            desk.set { $0.facts[Desk.window] = isMissingFirst ? known : missing }
        }
        #expect(try await rig.error() == .unavailable)
    }

    @Test func aStartTimeThatIsNeverKnownDoesNotPreventACapture() async throws {
        let rig = Rig()
        rig.desk.set { $0.facts[Desk.window] = WindowFacts(size: CGSize(width: 800, height: 600), isOnScreen: true, process: nil) }
        _ = try await rig.result().get()
    }

    @Test func aFailureWithoutACloseIsUnavailable() async throws {
        let rig = Rig()
        rig.desk.set { $0.imageError = LiveCaptureSystem.translate(CocoaError(.fileNoSuchFile)) }
        #expect(try await rig.error() == .unavailable)
    }
}
