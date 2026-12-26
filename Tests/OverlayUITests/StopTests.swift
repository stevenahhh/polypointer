import SeatCore
import SeatEngine
import Testing
@testable import OverlayUI

@MainActor
struct StopTests {
    private let harness = OverlayHarness()
    private var overlay: SeatOverlay { harness.overlay }

    @Test func aSecondStopFromHereDoesNotUndoALaterResume() async throws {
        try await within { await overlay.stopAll().value }
        harness.showEngine()
        let second = overlay.stopAll()
        let resume = try #require(overlay.askToResume())
        try await harness.prompt.surface.shown.wait()
        try await within { await second.value }
        harness.showEngine()
        #expect(harness.control.truth.stopEpoch == 2)
        #expect(harness.prompt.surface.isVisible)
        harness.prompt.settle()
        harness.prompt.click(.approve)
        try await within { await resume.value }
        #expect(harness.control.calls == ["stop", "stop", "resume"])
    }

    @Test(arguments: [
        (.humanStop, "No agent acts"), (.macSlept, "The Mac went to sleep."), (.screenLocked, "The screen was locked."),
        (.otherUser, "Another user took over."), (.screenLockUnknown, "Polypointer cannot tell"),
    ] as [(StopCause, String)])
    func theMenuSaysWhyTheAgentsAreStopped(_ cause: StopCause, _ start: String) async throws {
        try await within { await overlay.stopAll(for: cause).value }
        harness.showEngine()
        #expect(harness.titles.first == "Stopped")
        #expect(overlay.menu.menu.items[0].subtitle?.hasPrefix(start) == true)
    }

    @Test(arguments: [
        (.humanStop, "Agents stopped."), (.macSlept, "Agents stopped. The Mac went to sleep. Resume when you are ready."),
        (.screenLocked, "Agents stopped. The screen was locked. Resume when you are ready."),
    ] as [(StopCause, String)])
    func everyStopAndResumeIsAnnouncedOnce(_ cause: StopCause, _ text: String) async throws {
        harness.showEngine()
        #expect(harness.spoken.isEmpty)
        try await within { await overlay.stopAll(for: cause).value }
        for _ in 0..<2 { harness.showEngine() }
        #expect(harness.spoken == [text])
        for _ in 0..<2 { harness.apply(.resumed) }
        #expect(harness.spoken == [text, "Agents can act again."])
    }

    @Test func aForeignStopTheOverlayHasNotSeenStillWins() async throws {
        try await within { await overlay.stopAll().value }
        harness.showEngine()
        let resume = try #require(overlay.askToResume())
        try await harness.prompt.surface.shown.wait()
        _ = harness.control.change(.stopped(epoch: 2))
        harness.prompt.settle()
        harness.prompt.click(.approve)
        try await within { await resume.value }
        #expect(harness.control.calls == ["stop"])

        // The person decides again and knows of that stop, so the late news of it ends nothing.
        try await harness.prompt.pause()
        let later = try #require(overlay.askToResume())
        try await harness.prompt.surface.shown.wait(for: 2)
        harness.showEngine()
        harness.prompt.settle()
        harness.prompt.click(.approve)
        try await within { await later.value }
        #expect(harness.control.calls == ["stop", "resume"])
    }

    /// The engine can be stuck, so none of this waits for its news.
    @Test func aStopShowsAtOnceAtTheCursorsInTheMenuAndOnThePrompt() async throws {
        var cursors: [CursorStyle.State?] { [0, 1].map { harness.cursors.surface(slot: $0)?.style.state } }
        for slot in [0, 1] {
            harness.apply(.opened(Fixture.seat(slot)))
            harness.apply(.leased(Fixture.seat(slot), Fixture.window))
        }
        harness.apply(Fixture.acting(Fixture.seat(0), nil))
        let question = try await harness.prompt.ask(.action(Fixture.request(label: "Send", slot: 1)))
        #expect(cursors == [.acting, .waiting])
        let before = harness.control.truth
        overlay.stopAll()
        // Nothing heard yet, then a look that began before the stop, then one from after it.
        for look in [nil, before, harness.control.truth] {
            if let look { overlay.show(SeatBoard(snapshot: look)) }
            #expect(cursors == [.stopped, .stopped])
            #expect(harness.titles.first == "Stopped")
            #expect(!harness.prompt.surface.isVisible)
            #expect(harness.spoken == ["Agents stopped."])
        }
        #expect(try await within { await question.value } == .unanswered)
        harness.apply(.resumed)
        #expect(cursors == [.acting, .idle])
        #expect(harness.titles.first == "Agents can act")
    }

    /// A stop from elsewhere is in force before the overlay hears of it.
    @Test(arguments: [PromptSubject.action(Fixture.request), .newApp(Fixture.app(.unproven))])
    func aPromptTakesNoApprovalAfterAStopNobodyHasToldOf(_ subject: PromptSubject) async throws {
        let question = try await harness.prompt.ask(subject)
        harness.prompt.settle()
        _ = harness.control.change(.stopped(epoch: 1))
        harness.prompt.click(.approve)
        #expect(try await within { await question.value } == .unanswered)
        #expect(harness.titles.first == "Stopped")
    }

    /// The overlay knows the first stop, and the engine has told of neither.
    @Test(arguments: [true, false])
    func aSecondStopFromElsewhereEndsAPromptFromAfterTheFirst(isFirstFromHere: Bool) async throws {
        if isFirstFromHere { overlay.stopAll() } else {
            _ = harness.control.change(.stopped(epoch: 1))
            overlay.show(SeatBoard())
        }
        let question = try await harness.prompt.ask(.newApp(Fixture.app(.unproven)))
        harness.prompt.settle()
        _ = harness.control.change(.stopped(epoch: 2))
        harness.prompt.click(.approve)
        #expect(try await within { await question.value } == .unanswered)
    }

    @Test func aPromptFromAfterTheStopTakesAnApproval() async throws {
        overlay.stopAll()
        let question = try await harness.prompt.ask(.newApp(Fixture.app(.unproven)))
        harness.prompt.settle()
        harness.prompt.click(.approve)
        #expect(try await within { await question.value } == .approved)
    }

    @Test func stopFromTheMenuStopsAndClosesPrompts() async throws {
        let task = try await harness.prompt.ask()
        harness.press(1)
        #expect(!harness.prompt.surface.isVisible)
        #expect(try await within { await task.value } == .unanswered)
        try await harness.control.stopped.wait()
        #expect(harness.control.calls == ["stop"])
    }

    @Test func aStopFromElsewhereClosesPromptsToo() async throws {
        let task = try await harness.prompt.ask()
        harness.apply(.stopped(epoch: 1))
        #expect(try await within { await task.value } == .unanswered)
    }

    @Test func resumeNeedsAStoppedEngineAndAHardwareClick() async throws {
        #expect(overlay.askToResume() == nil)
        harness.apply(.stopped(epoch: 1))
        harness.press(2)
        try await harness.prompt.surface.shown.wait()
        #expect(harness.prompt.surface.history.last?.subject == .resume(after: .humanStop))
        harness.prompt.settle()
        harness.prompt.click(.approve, input: harness.prompt.hardware.postedClick())
        #expect(harness.prompt.surface.isVisible)
        #expect(harness.control.resumed.count == 0)
        harness.prompt.click(.approve)
        try await harness.control.resumed.wait()
        #expect(harness.control.calls == ["resume"])
    }

    @Test func aStopWhileTheResumePromptIsOpenWins() async throws {
        harness.apply(.stopped(epoch: 1))
        let resume = try #require(overlay.askToResume())
        try await harness.prompt.surface.shown.wait()
        harness.registrar.press()
        overlay.follow()
        harness.press(1)
        let stop = overlay.stopAll()
        try await within { await stop.value }
        try await within { await resume.value }
        #expect(harness.control.resumed.count == 0)
    }

    @Test func aStopFromElsewhereRightAfterTheApprovingClickWins() async throws {
        harness.apply(.stopped(epoch: 1))
        let resume = try #require(overlay.askToResume())
        try await harness.prompt.surface.shown.wait()
        harness.prompt.settle()
        harness.prompt.click(.approve)
        harness.apply(.stopped(epoch: 2))
        try await within { await resume.value }
        #expect(harness.control.resumed.count == 0)
    }

    @Test func theShortcutStopsAndNeverResumes() async throws {
        overlay.follow()
        harness.registrar.press()
        try await harness.control.stopped.wait()
        harness.apply(.stopped(epoch: 1))
        harness.registrar.press()
        try await harness.control.stopped.wait(for: 2)
        #expect(harness.control.calls == ["stop", "stop"])
        #expect(harness.prompt.surface.history.isEmpty)
        overlay.shutDown()
        #expect(harness.registrar.registered == nil)
    }
}

@MainActor
struct RealEngineStopTests {
    @Test func aForeignStopRightBeforeTheResumeIsNotLost() async throws {
        let host = SeatHost(backends: [], humanFocus: NoFocus(), denyList: try .bundled(), clock: FakeClock())
        let control = StopControl(
            stopEpoch: { await host.snapshot().stopEpoch }, beginStop: { host.beginStop(for: $0) },
            resumeAll: {
                await host.stopAll()
                await host.resume(since: $0)
            }
        )
        try await within { await control.stop().value }
        try await within { await control.resume(decidedAfter: control.mark).value }
        #expect(await host.snapshot().isStopped)
    }

    @Test func aResumeWithoutAForeignStopResumes() async throws {
        let host = SeatHost(backends: [], humanFocus: NoFocus(), denyList: try .bundled(), clock: FakeClock())
        let control = StopControl(
            stopEpoch: { await host.snapshot().stopEpoch }, beginStop: { host.beginStop(for: $0) }, resumeAll: { await host.resume(since: $0) }
        )
        try await within { await control.stop().value }
        try await within { await control.stop().value }
        try await within { await control.resume(decidedAfter: control.mark).value }
        #expect(await !host.snapshot().isStopped)
    }

    @Test func aStopRightAfterTheApprovingClickWins() async throws {
        let host = SeatHost(backends: [], humanFocus: NoFocus(), denyList: try .bundled(), clock: FakeClock())
        let harness = OverlayHarness(engine: host)
        await host.stopAll()
        harness.apply(.stopped(epoch: 1))
        let resume = try #require(harness.overlay.askToResume())
        try await harness.prompt.surface.shown.wait()
        harness.prompt.settle()
        harness.prompt.click(.approve)
        let stop = harness.overlay.stopAll()
        try await within { await stop.value }
        try await within { await resume.value }
        #expect(await host.snapshot().isStopped)
    }
}
