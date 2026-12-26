import Foundation
import Synchronization
import Testing
@testable import OverlayUI

@MainActor
final class FakePromptSurface: PromptSurface {
    let shown = Counter()
    private(set) var history: [(id: UInt64, subject: PromptSubject)] = []
    private(set) var isVisible = false
    private(set) var state = PromptState()

    var current: UInt64 { history.last?.id ?? 0 }

    func show(_ subject: PromptSubject, id: UInt64) {
        history.append((id, subject))
        isVisible = true
        state = PromptState()
        shown.add()
    }

    func update(_ state: PromptState) { self.state = state }

    func hide() { isVisible = false }
}

/// The clock of the prompt and the events that a device and a program send.
final class FakeHardware: Sendable {
    private let state = Mutex<TimeInterval>(1000)

    var policy: HardwareInputPolicy { HardwareInputPolicy(uptime: { self.state.withLock { $0 } }) }

    func pass(_ seconds: TimeInterval) { state.withLock { $0 += seconds } }

    /// Either half of a real click, with the fields that a device gives.
    func click() -> InputFacts {
        InputFacts(sourcePID: 0, sourceStateID: 1, userData: 0, timestamp: state.withLock { $0 })
    }

    /// A click that a program posted: it carries the number of that program.
    func postedClick() -> InputFacts {
        InputFacts(sourcePID: 4242, sourceStateID: 0, userData: 0, timestamp: state.withLock { $0 })
    }
}

@MainActor
final class PromptHarness {
    let clock = FakeClock()
    let surface = FakePromptSurface()
    let hardware = FakeHardware()
    let center: PromptCenter

    init() {
        center = PromptCenter(clock: clock, timeout: .seconds(60), engineTimeout: .seconds(60), policy: hardware.policy, surface: surface)
    }

    /// Starts a request and returns once it is waiting for an answer.
    func ask(_ subject: PromptSubject = .action(Fixture.request)) async throws -> Task<PromptAnswer, Never> {
        let before = center.openRequests
        let started = Counter()
        let task = Task {
            started.add()
            return await center.answer(subject)
        }
        // The task runs on this actor up to the point where the request is queued.
        try await started.wait()
        try #require(center.openRequests == before + 1)
        return task
    }

    func click(_ choice: PromptChoice, prompt: UInt64? = nil, input: InputFacts? = nil) {
        let prompt = prompt ?? surface.current
        center.mouseDown(choice, prompt: prompt, input: input ?? hardware.click())
        center.mouseUp(choice, prompt: prompt, input: input ?? hardware.click())
    }

    /// Returns once every timer that was running has ended; cancelled ones end by themselves.
    func timersEnd() async throws {
        for timer in center.timers.values { try await within { await timer.value } }
    }

    /// Past the time in which clicks still count as aimed at something else.
    func settle() { hardware.pass(1) }

    /// Past the gap between two prompts.
    func pause() async throws {
        clock.advance(by: PromptCenter.pause)
        try await within { [center] in while await center.isPausing { await Task.yield() } }
    }
}
