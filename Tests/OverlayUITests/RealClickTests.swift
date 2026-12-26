import Foundation
import SeatCore
import Testing
@testable import OverlayUI

/// The 24 halves of the real trackpad clicks that were measured on macOS 27.3 (26C62), 6 tapped or pressed clicks in
/// click-facts.txt and 6 in click-lag.txt. `down` and `up` are the seconds from the time stamp of the half to the moment
/// it reached the handler. The fields of the 12 halves of the first file were sender 0, state 1 and no user data.
@MainActor
struct RealClickTests {
    let prompt = PromptHarness()

    struct Measured: CustomTestStringConvertible, Sendable {
        let name: String
        let down: TimeInterval
        let up: TimeInterval

        var testDescription: String { name }

        static let all: [Measured] = [
            Measured(name: "tap 1", down: 0.0103, up: 0.0032), Measured(name: "tap 2", down: 0.0077, up: 0.0013),
            Measured(name: "tap 3", down: 0.0019, up: 0.0032), Measured(name: "press 1", down: 0.0076, up: 0.0031),
            Measured(name: "press 2", down: 0.0062, up: 0.0031), Measured(name: "press 3", down: 0.0035, up: 0.0009),
            Measured(name: "lag 1", down: 0.0086, up: 0.0008), Measured(name: "lag 2", down: 0.0061, up: 0.0031),
            Measured(name: "lag 3", down: 0.0035, up: 0.0010), Measured(name: "lag 4", down: 0.0057, up: 0.0031),
            Measured(name: "lag 5", down: 0.0029, up: 0.0027), Measured(name: "lag 6", down: 0.0016, up: 0.0034),
        ]
    }

    private func answer(_ task: Task<PromptAnswer, Never>) async throws -> PromptAnswer { try await within { await task.value } }

    @Test(arguments: Measured.all, [PromptChoice.approve, .deny])
    func aMeasuredRealClickAnswersAtOnce(measured: Measured, choice: PromptChoice) async throws {
        let task = try await prompt.ask()
        prompt.settle()
        let id = prompt.surface.current, hardware = prompt.hardware
        let down = hardware.click()
        hardware.pass(measured.down)
        prompt.center.mouseDown(choice, prompt: id, input: down)
        hardware.pass(0.1)
        let up = hardware.click()
        hardware.pass(measured.up)
        prompt.center.mouseUp(choice, prompt: id, input: up)
        #expect(!prompt.surface.isVisible)
        #expect(try await answer(task) == (choice == .approve ? .approved : .denied))
        try await prompt.timersEnd()
        #expect(prompt.center.timers.isEmpty)
    }

    @Test(arguments: [
        PromptSubject.action(Fixture.request), .newApp(Fixture.app(.unproven)), .resume(after: .humanStop),
    ])
    func everyKindOfPromptTakesARealClick(subject: PromptSubject) async throws {
        let task = try await prompt.ask(subject)
        prompt.settle()
        prompt.click(.approve)
        #expect(try await answer(task) == .approved)
    }

    @Test func aPostedClickBesideARealOneStaysRefused() async throws {
        let task = try await prompt.ask()
        prompt.settle()
        let id = prompt.surface.current, center = prompt.center, hardware = prompt.hardware
        center.mouseDown(.approve, prompt: id, input: hardware.click())
        center.mouseUp(.approve, prompt: id, input: hardware.postedClick())
        center.mouseDown(.approve, prompt: id, input: hardware.postedClick())
        center.mouseUp(.approve, prompt: id, input: hardware.click())
        #expect(prompt.surface.isVisible)
        #expect(prompt.surface.state.refusedClicks == 2)
        center.cancelAll()
        #expect(try await answer(task) == .unanswered)
    }
}
