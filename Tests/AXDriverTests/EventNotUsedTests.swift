import ApplicationServices
import SeatCore
import Testing
@testable import AXDriver

/// The permit counts an event when it is authorized, which is before the last look. When the last look ends the action before the app is
/// called, nothing was sent, so the event is given back and the engine tells that nothing was done. When the app may have been called, it
/// stays counted.
@Suite struct EventNotUsedTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    private func field() async throws -> ElementRef {
        app.add(20, "AXStaticText", value: .text("Draft saved"))
        app.add(30, "AXTextField", value: .text("Body")) { $0.settable = [.value, .selectedText]; $0.selection = NSRange(location: 4, length: 0) }
        _ = try await harness.observe()
        return try #require(harness.driver.references.reference(to: FakeApp.element(30), in: FakeApp.leased))
    }

    @Test func aTextThatIsStoppedAtTheLastLookIsToldAsNotDone() async throws {
        let target = try await field()
        // The field is another one between the first look and the last.
        harness.validity.during(1) { [app] in app.change { $0.change(30) { $0.value = .text("Other") } } }
        let error = try await harness.perform(.typeText("x", into: .element(target))).error
        #expect(error == .notDispatched(.staleElement) && app.sets.isEmpty)
        #expect(harness.validity.events == 0)
    }

    @Test func aPressThatIsStoppedAtTheLastLookIsToldAsNotDone() async throws {
        app.addButton(10, "Light")
        let target = try await harness.ref("Light")
        harness.validity.during(1) { [app] in app.change { $0.replace(10, with: 99) } }
        let error = try await harness.perform(.click(.element(target))).error
        #expect(error == .notDispatched(.staleElement) && app.pressed.isEmpty)
        #expect(harness.validity.events == 0)
    }

    @Test func aStopBetweenThePermitAndTheCallIsToldAsNothingPosted() async throws {
        let target = try await field()
        harness.validity.during(1) { [validity = harness.validity] in validity.stop() }
        let error = try await harness.perform(.typeText("x", into: .element(target))).error
        #expect(error == .stopped && app.sets.isEmpty)
        #expect(harness.validity.events == 0)
    }

    @Test func anActionThatCalledTheAppStaysCounted() async throws {
        let target = try await field()
        let error = try await harness.perform(.typeText("x", into: .element(target))).error
        #expect(error == nil && app.sets == [30])
        #expect(harness.validity.events == 1)
    }

    @Test func aPressThatTheAppAnswersWithAnErrorStaysCounted() async throws {
        app.addButton(10, "Light")
        let target = try await harness.ref("Light")
        app.change { $0.actionError = .invalidElement; $0.onPress = { _, _ in } }
        let found = try await harness.perform(.click(.element(target)))
        #expect(found.error == nil && !found.isVerified && app.pressed.count == 1)
        #expect(harness.validity.events == 1)
    }

    @Test func aLookThatEndsBeforeTheAuthorizationPostsNothing() async throws {
        let target = try await field()
        app.change { $0.change(20) { $0.value = .text("Sending") } }
        _ = try await harness.perform(.typeText("x", into: .element(target)), mustBeUnchanged: true)
        #expect(harness.validity.events == 0 && app.sets.isEmpty)
    }

    /// Pressing button 10 writes "on" into text 20 beside it.
    private func addLamp() {
        app.add(8, "AXGroup")
        app.addButton(10, "Light", to: 8)
        app.add(20, "AXStaticText", value: .text("off"), to: 8)
        app.change { $0.onPress = { _, state in state.change(20) { $0.value = .text("on") } } }
    }

    @Test func aStepThatWasGivenUpIsToldAsNotDone() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        let blocker = Blocker()
        harness.validity.during(1) { [app] in app.change { $0.blockers[.focusedWindow] = blocker } }
        let action = harness.start(.click(.element(ref)))
        try await blocker.entered()
        harness.clock.advance(by: Harness.timeout)
        #expect(try await harness.end(action).error == .notDispatched(.noAnswer))
        blocker.open()
        try await harness.release()
        #expect(app.pressed.isEmpty && harness.validity.events == 0)
    }

    @Test func aStepThatAReleaseDroppedIsToldAsNotDone() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        let blocker = Blocker()
        harness.validity.during(1) { [app] in app.change { $0.blockers[.focusedWindow] = blocker } }
        let action = harness.start(.click(.element(ref)))
        try await blocker.entered()
        let release = Task { try await harness.release() }
        try await harness.releaseIsWaiting()
        blocker.open()
        try await release.value
        #expect(try await harness.end(action).error == .stopped)
        #expect(app.pressed.isEmpty && harness.validity.events == 0)
    }

    @Test func aPressThatHangsStaysCounted() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        let blocker = app.hang(.press)
        let action = harness.start(.click(.element(ref)))
        try await blocker.entered()
        harness.clock.advance(by: Harness.timeout)
        guard case .dispatchedUnverified? = try await harness.end(action).error else {
            Issue.record("a press that hangs may still act")
            return
        }
        #expect(harness.validity.events == 1)
        blocker.open()
        try await harness.release()
    }

    /// The window was made main, which the person may notice, and then the last look ended the press: the event stays counted, so the
    /// receipt says that the action may have had an effect.
    @Test func aStepThatMadeTheWindowMainKeepsItsEventCounted() async throws {
        let own = FakeApp(), harness = Harness(app: own, calls: own, windows: own, makesWindowMain: true)
        own.add(8, "AXGroup")
        own.addButton(10, "Light", to: 8)
        own.change { state in
            (state.focused, state.main) = (FakeApp.humanWindow, FakeApp.humanWindow)
            state.onSet = { id, _, _, state in
                (state.focused, state.main) = (id, id)
                state.elements[10]?.attributes.label = "Other"
            }
        }
        _ = try await harness.observe()
        let target = try #require(harness.driver.references.reference(to: FakeApp.element(10), in: FakeApp.leased))
        let error = try await harness.perform(.click(.element(target))).error
        #expect(error == .notDispatched(.staleElement))
        #expect(own.sets == [FakeApp.root] && own.pressed.isEmpty)
        #expect(harness.validity.events == 1)
    }
}
