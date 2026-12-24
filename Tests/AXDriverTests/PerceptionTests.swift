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
        #expect(content.elements.count == 4)
        #expect(!content.isComplete)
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

    @Test func saysWhyAWindowCannotBeRead() async throws {
        app.change { $0.match = .notFound }
        #expect(try await observeError() == .windowGone)
        app.change { $0.match = .ambiguous }
        #expect(try await observeError() == .ambiguousWindow)
        app.change { state in
            state.match = .one(FakeApp.window(FakeApp.root))
            state.isTrusted = false
            state.hasQuit = true
        }
        #expect(try await observeError() == .permissionMissing)
    }

    @Test func signalsDescribeWhatTheClassifierNeeds() async throws {
        app.add(10, "AXGroup")
        app.add(11, "AXTextField", value: .text("me"), to: 10)
        app.addButton(12, "결제", to: 10)
        app.addButton(13, nil)
        app.addSecureField(14, "secret")
        app.change { $0.elements[FakeApp.root]!.links[.defaultButton] = 12 }
        let refs = try await harness.observe().elements
        let pay = try await harness.signals(#require(refs.first { $0.label == "결제" }).ref)
        #expect(pay.role == "AXButton")
        #expect(pay.label == "결제")
        #expect(pay.isDefaultButton)
        #expect(pay.isInForm)
        let icon = try await harness.signals(#require(refs.first { $0.role == "AXButton" && $0.label == nil }).ref)
        #expect(icon.label == nil)
        #expect(!icon.isDefaultButton)
        #expect(icon.identity != pay.identity)
        let password = try await harness.signals(#require(refs.first { $0.label == "Password" }).ref)
        #expect(password.isSecure)
        #expect(app.change { $0.secretReads } == 0)
    }

    @Test func theIdentityStaysUntilTheTargetChanges() async throws {
        app.addButton(10, "저장")
        let ref = try await harness.ref("저장")
        let first = try await harness.signals(ref)
        app.addButton(11, "Other")
        _ = try await harness.observe()
        #expect(try await harness.signals(ref) == first)
        app.change { state in state.change(10) { $0.attributes.label = "삭제" } }
        #expect(try await signalsError(ref) == .staleElement)
        let renamed = try await harness.ref("삭제")
        #expect(try await harness.signals(renamed).identity != first.identity)
    }

    @Test func aMarkedFormCountsAsAForm() async throws {
        app.add(10, "AXGroup") { $0.attributes.subrole = "AXLandmarkForm" }
        app.add(11, "AXGroup", to: 10)
        app.addButton(12, "Go", to: 11)
        app.addButton(13, "Elsewhere")
        #expect(try await harness.signals(harness.ref("Go")).isInForm)
        #expect(try await !harness.signals(harness.ref("Elsewhere")).isInForm)
    }
}
