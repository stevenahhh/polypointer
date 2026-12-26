import CoreGraphics
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit
import Testing
@testable import AXDriver

@Suite struct PerceptionTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    private func perceptionError(_ body: @escaping @Sendable () async throws -> Void) async throws -> AXPerceptionError? {
        do {
            try await within(body)
            return nil
        } catch let error as AXPerceptionError {
            return error
        }
    }

    private func observeError() async throws -> AXPerceptionError? {
        try await perceptionError { [harness] in _ = try await harness.driver.observe(FakeApp.leased) }
    }

    private func signalsError(_ ref: ElementRef) async throws -> AXPerceptionError? {
        try await perceptionError { [harness] in _ = try await harness.signals(ref) }
    }

    @Test func showsTheWindowInReadingOrderWithFramesInsideIt() async throws {
        app.add(10, "AXGroup")
        app.addButton(12, "Save")
        app.add(11, "AXCheckBox", label: "Wrap", value: .number(1), to: 10) { $0.attributes.isEnabled = false }
        let content = try await harness.observe()
        #expect(content.isComplete)
        #expect(content.elements.map(\.role) == ["AXWindow", "AXGroup", "AXCheckBox", "AXButton"])
        #expect(content.elements[2].value == "1")
        #expect(content.elements[2].isEnabled == false)
        #expect(content.elements[3].frame == CGRect(x: 10, y: 20, width: 80, height: 20))
    }

    @Test func namesASecureFieldButNeverReadsItsValueOrParts() async throws {
        app.addSecureField(10, "hunter2")
        app.add(11, "AXStaticText", value: .text("•••••••"), to: 10)
        let content = try await harness.observe()
        #expect(content.elements.map(\.role) == ["AXWindow", "AXSecureTextField"])
        #expect(content.elements[1].value == nil)
        #expect(content.elements[1].label == "Password")
        #expect(app.change { $0.secretReads } == 0)
    }

    @Test func descriptionsContainNoContent() async throws {
        app.add(10, "AXStaticText", label: "private label", value: .text("private value"))
        let content = try await harness.observe()
        var dumped = ""
        dump(content, to: &dumped)
        for text in [dumped, "\(content)", String(reflecting: content)] { #expect(!text.contains("private")) }
    }

    @Test func aReferenceOutlivesNewValuesButNotReplacementOrANewLabel() async throws {
        app.add(10, "AXTextArea", value: .text("a"))
        app.addButton(11, "Save")
        app.addButton(12, "Cancel")
        let before = try await harness.observe().elements.map(\.ref)
        app.change { state in
            state.change(10) { $0.value = .text("b") }
            state.change(11) { $0.attributes.label = "Delete" }
            state.replace(12, with: 13)
        }
        let after = try await harness.observe().elements.map(\.ref)
        #expect(after[0] == before[0])
        #expect(after[1] == before[1])
        #expect(!before.contains(after[2]))
        #expect(!before.contains(after[3]))
        for ref in [before[2], before[3]] {
            #expect(try await signalsError(ref) == .staleElement)
        }
    }

    @Test func anElementThatMovedToAnotherParentGetsANewReference() async throws {
        app.add(10, "AXGroup")
        app.addButton(11, "Save", to: 10)
        let before = try await harness.ref("Save")
        app.change { state in
            state.change(10) { $0.children = [] }
            state.change(FakeApp.root) { $0.children = [10, 11] }
        }
        #expect(try await harness.ref("Save") != before)
    }

    @Test func aVeryLargeWindowIsReadUpToTheLimit() async throws {
        app.change { state in
            state.change(FakeApp.root) { $0.children = Array(1000..<101_000) }
            for id in Int32(1000)..<1500 { state.elements[id] = FakeElement(attributes: AXAttributes(role: "AXRow")) }
        }
        let content = try await harness.observe()
        #expect(content.elements.count == 1 + WindowTree.Limits().childrenPerElement)
        #expect(!content.isComplete)
    }

    @Test func theNumberOfElementsIsLimitedAcrossTheWindow() async throws {
        let harness = Harness(limits: WindowTree.Limits(elements: 10, depth: 64, childrenPerElement: 6))
        for group in Int32(10)..<15 {
            harness.app.add(group, "AXGroup")
            for child in 0..<Int32(5) { harness.app.add(group * 10 + child, "AXButton", to: group) }
        }
        let content = try await harness.observe()
        #expect(content.elements.count == 10)
        #expect(!content.isComplete)
        // The top level is complete although the first group alone could have used up the limit.
        #expect(content.elements.count { $0.role == "AXGroup" } == 5)
    }

    @Test func aVeryDeepWindowIsReadUpToTheLimit() async throws {
        app.change { state in
            state.change(FakeApp.root) { $0.children = [1000] }
            for id in Int32(1000)..<21_000 {
                state.elements[id] = FakeElement(attributes: AXAttributes(role: "AXGroup"), children: [id + 1])
            }
        }
        let content = try await harness.observe()
        #expect(content.elements.count == 1 + WindowTree.Limits().depth)
        #expect(!content.isComplete)
    }

    @Test func aWindowThatContainsItselfIsReadOnce() async throws {
        app.add(10, "AXGroup")
        app.change { state in state.change(10) { $0.children = [FakeApp.root, 10] } }
        let content = try await harness.observe()
        #expect(content.elements.count == 2)
        #expect(content.isComplete)
    }

    @Test func readingStopsWhenItsTimeIsUp() async throws {
        for id in Int32(10)..<20 { app.add(id, "AXButton") }
        let clock = harness.clock
        app.change { $0.beforeEach[.attributes] = { _ in clock.advance(by: .milliseconds(300)) } }
        let content = try await harness.observe()
        #expect(content.elements.count == 7)
        #expect(!content.isComplete)
    }

    /// Observing again would not help, so the answer is not that the element is stale.
    @Test func aWindowThatCannotBeReadInTimeSaysSo() async throws {
        for id in Int32(10)..<20 { app.add(id, "AXButton", label: "b\(id)") { $0.canPress = true } }
        let ref = try await harness.ref("b10"), clock = harness.clock
        app.change { $0.beforeEach[.attributes] = { _ in clock.advance(by: .milliseconds(300)) } }
        #expect(try await signalsError(ref) == .windowTooLarge)
        #expect(try await harness.perform(.click(.element(ref))).error == .notDispatched(.windowTooLarge))
        #expect(app.pressed.isEmpty)
        let condition = try #require(Condition(.textPresent, text: "done"))
        await #expect(throws: AXPerceptionError.windowTooLarge) { try await harness.driver.waitFor(condition, in: FakeApp.leased) }
    }

    @Test func longTextIsClippedAndSaidToBeIncomplete() async throws {
        app.add(10, "AXTextArea", value: .text(String(repeating: "가", count: 5000)))
        let content = try await harness.observe()
        #expect(content.elements[1].value?.count == 2000)
        #expect(!content.isComplete)
    }

    @Test func aHungAppDoesNotBlockTheReaderOrAnotherApp() async throws {
        let blocker = app.hang(.attributes)
        let error = Task { try await observeError() }
        try await blocker.entered()
        let lanes = harness.lanes
        let deadline = harness.clock.now + .seconds(60)
        let other = try await within {
            try await lanes.withTurn(for: 999, until: deadline) { turn in try await turn.call(until: deadline) { 1 } }
        }
        #expect(other == 1)
        harness.clock.advance(by: AccessibilityDriver.readTimeout)
        #expect(try await within { try await error.value } == .notReadable)
        blocker.open()
    }

    @Test func asksAgainWhileTheWindowIsChangingAndFreesTheLaneMeanwhile() async throws {
        harness.clock.holdShortSleeps()
        app.change { $0.matches = [.changed] }
        let observing = Task { try await harness.observe() }
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        // The catalog needs a turn of the same lane to settle the change.
        let lanes = harness.lanes
        let deadline = harness.clock.now + .seconds(60)
        try await within { try await lanes.withTurn(for: FakeApp.pid, until: deadline) { _ in } }
        harness.clock.advance(by: .milliseconds(100))
        #expect(try await within { try await observing.value }.elements.count == 1)
        #expect(app.count(.match) == 2)
    }

    @Test func givesUpOnAWindowThatNeverStopsChanging() async throws {
        app.change { $0.match = .changed }
        #expect(try await observeError() == .notReadable)
        #expect(app.count(.match) == AccessibilityDriver.changedDelays.count + 1)
    }

    @Test func saysWhatBlocksTheWindow() async throws {
        #expect(try await harness.observe().blockedBy == nil)
        app.change { $0.modal = [FakeApp.humanWindow] }
        #expect(try await harness.observe().blockedBy == .dialog)
        // The sheet of another window, and the leased window itself, block nothing here.
        app.change { state in state.change(FakeApp.humanWindow) { $0.attributes.role = "AXSheet" } }
        #expect(try await harness.observe().blockedBy == nil)
        // Of two modal windows it is not known which one can be used.
        app.change { state in state.change(FakeApp.humanWindow) { $0.attributes.role = "AXWindow" } }
        app.change { $0.modal = [FakeApp.root, FakeApp.humanWindow] }
        #expect(try await harness.observe().blockedBy == nil)
        app.change { $0.modal = [FakeApp.root] }
        #expect(try await harness.observe().blockedBy == nil)
        // A page can claim to be a sheet, but not directly in the window.
        app.add(8, "AXWebArea")
        app.add(9, "AXSheet", to: 8)
        #expect(try await harness.observe().blockedBy == nil)
        app.add(10, "AXSheet")
        #expect(try await harness.observe().blockedBy == .sheet)
    }

    @Test func saysWhyAWindowCannotBeRead() async throws {
        app.change { ($0.match, $0.isListed) = (.notFound, false) }
        #expect(try await observeError() == .windowGone)
        // It exists, but the app does not show it, as on another Space.
        app.change { $0.isListed = true }
        #expect(try await observeError() == .notReadable)
        // The window server lists it, and no match ever found it on screen: the person has to show it once.
        app.change { $0.isWaitingToBeShown = true }
        #expect(try await observeError() == .windowOnOtherSpace)
        app.change { $0.isWaitingToBeShown = false }
        app.change { $0.match = .ambiguous }
        #expect(try await observeError() == .ambiguousWindow)
        app.change { state in
            state.match = .one(FakeApp.window(FakeApp.root))
            state.isTrusted = false
            state.hasQuit = true
        }
        #expect(try await observeError() == .permissionMissing)
    }
}
