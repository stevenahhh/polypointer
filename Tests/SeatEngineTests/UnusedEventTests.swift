import SeatCore
import Testing
@testable import SeatEngine

/// A backend that authorized an event and then gave it back because it never called the app has done nothing, and the receipt says so.
/// One that keeps an event, or posted a second one, is not believed when it claims that nothing was dispatched.
@Suite struct UnusedEventTests {
    private let click = Fixture.click

    @Test func anEventThatWasGivenBackLeavesARefusalAndNotAnUncertainAction() async throws {
        let backend = FakeBackend(.accessibility, script: { _, permit throws(ActionError) in
            try permit.authorize(texts: .compared)
            permit.returnUnusedEvent()
            throw .notDispatched(.staleElement)
        })
        let h = try Harness([backend])
        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .refused(.staleElement))
    }

    @Test func oneOfTwoEventsThatWasGivenBackLeavesTheOtherCounted() async throws {
        let backend = FakeBackend(.accessibility, script: { _, permit throws(ActionError) in
            try permit.authorize(texts: .compared)
            try permit.authorize(texts: .compared)
            permit.returnUnusedEvent()
            throw .notDispatched(.staleElement)
        })
        let h = try Harness([backend])
        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .uncertain(Observation("backend reported nothing dispatched after 1 authorized events")))
    }

    @Test func aBackendThatKeepsTheEventIsNotBelievedThatNothingWasDispatched() async throws {
        let backend = FakeBackend(.accessibility, script: FakeBackend.failingAfterDispatch(.notDispatched(.staleElement)))
        let h = try Harness([backend])
        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .uncertain(Observation("backend reported nothing dispatched after 1 authorized events")))
    }

    @Test func anEventThatWasGivenBackTwiceIsGivenBackOnce() async throws {
        let backend = FakeBackend(.accessibility, script: { _, permit throws(ActionError) in
            try permit.authorize(texts: .compared)
            permit.returnUnusedEvent()
            permit.returnUnusedEvent()
            throw .notDispatched(.staleElement)
        })
        let h = try Harness([backend])
        #expect(try await h.perform(click, try await h.seat()).outcome == .refused(.staleElement))
    }

    @Test func aSecondReturnDoesNotHideAnEventThatWasPosted() async throws {
        let backend = FakeBackend(.accessibility, script: { _, permit throws(ActionError) in
            try permit.authorize(texts: .compared)
            try permit.authorize(texts: .compared)
            permit.returnUnusedEvent()
            permit.returnUnusedEvent()
            throw .notDispatched(.staleElement)
        })
        let h = try Harness([backend])
        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .uncertain(Observation("backend reported nothing dispatched after 1 authorized events")))
    }

    @Test func anEventThatWasGivenBackDoesNotExcuseALaterOne() async throws {
        let backend = FakeBackend(.accessibility, script: { _, permit throws(ActionError) in
            try permit.authorize(texts: .compared)
            permit.returnUnusedEvent()
            try permit.authorize(texts: .compared)
            throw .notDispatched(.staleElement)
        })
        let h = try Harness([backend])
        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .uncertain(Observation("backend reported nothing dispatched after 1 authorized events")))
    }
}
