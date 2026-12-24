import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Testing
@testable import AXDriver
@testable import SystemKit

@Suite struct ConditionTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    private func judge(_ kind: Condition.Kind, _ text: String, within ref: ElementRef? = nil) throws -> Judgement {
        try harness.driver.judge(
            #require(Condition(kind, text: text, within: ref)), in: FakeApp.leased, root: FakeApp.element(FakeApp.root))
    }

    private func wait(_ kind: Condition.Kind, _ text: String, within ref: ElementRef? = nil) throws -> Task<Observation, any Error> {
        let condition = try #require(Condition(kind, text: text, within: ref))
        return Task { [harness] in try await harness.driver.waitFor(condition, in: FakeApp.leased) }
    }

    @Test func comparesPartsOfLabelsAndValuesWithCase() throws {
        app.add(10, "AXStaticText", value: .text("All changes Saved"))
        app.addButton(11, "Close")
        #expect(try judge(.textPresent, "Saved") == .holds)
        #expect(try judge(.textPresent, "saved") == .fails)
        #expect(try judge(.textPresent, "Clo") == .holds)
        #expect(try judge(.textAbsent, "Saved") == .fails)
        #expect(try judge(.textAbsent, "Error") == .holds)
    }

    @Test func comparesNormalizedScalars() throws {
        app.add(10, "AXStaticText", value: .text("저장됨 👩‍💻".decomposedStringWithCanonicalMapping))
        #expect(try judge(.textPresent, "저장") == .holds)
        // One scalar of an emoji that consists of several.
        #expect(try judge(.textPresent, "👩") == .holds)
        // A leading consonant alone is no part of a composed syllable.
        #expect(try judge(.textPresent, "\u{110C}") == .fails)
    }

    @Test func aTruncatedWindowProvesPresenceButNotAbsence() async throws {
        let harness = Harness(limits: WindowTree.Limits(elements: 2, depth: 64, childrenPerElement: 10))
        harness.app.add(10, "AXStaticText", value: .text("Saved"))
        harness.app.add(11, "AXStaticText", value: .text("Error"))
        let root = FakeApp.element(FakeApp.root)
        func judge(_ kind: Condition.Kind, _ text: String) throws -> Judgement {
            try harness.driver.judge(#require(Condition(kind, text: text)), in: FakeApp.leased, root: root)
        }
        #expect(try judge(.textPresent, "Saved") == .holds)
        #expect(try judge(.textAbsent, "Error") == .unknown)
        #expect(try judge(.textPresent, "Error") == .unknown)
    }

    @Test(arguments: [AXPart.label, .value])
    func aTextThatCannotBeReadProvesNoAbsence(part: AXPart) throws {
        app.add(10, "AXStaticText", value: .text("Saved")) { $0.attributes.unread = [part] }
        #expect(try judge(.textPresent, "Saved") == .holds)
        #expect(try judge(.textAbsent, "Error") == .unknown)
        #expect(try judge(.textPresent, "Error") == .unknown)
    }

    @Test func aSecureFieldTakesPartOnlyWithItsLabel() throws {
        app.addSecureField(10, "hunter2")
        #expect(try judge(.textPresent, "Password") == .holds)
        #expect(try judge(.textPresent, "hunter2") == .fails)
        #expect(try judge(.textAbsent, "hunter2") == .holds)
        #expect(app.change { $0.secretReads } == 0)
    }

    @Test(arguments: Condition.Kind.allCases)
    func aConditionThatOnlyASecureFieldCouldDecideNeverHolds(kind: Condition.Kind) async throws {
        app.add(9, "AXGroup", label: "Login")
        app.addSecureField(10, "hunter2", to: 9)
        app.add(20, "AXGroup", label: "Mixed")
        app.addSecureField(21, "x", to: 20)
        app.add(22, "AXStaticText", value: .text("hint"), to: 20)
        let elements = try await harness.observe().elements
        let group = try #require(elements.first { $0.label == "Login" }).ref
        let field = try #require(elements.first { $0.label == "Password" }).ref
        for ref in [group, field] {
            for text in ["hunter2", "Password", "Login", "absent"] { #expect(try judge(kind, text, within: ref) == .secure) }
        }
        let mixed = try #require(elements.first { $0.label == "Mixed" }).ref
        #expect(try judge(.textPresent, "hint", within: mixed) == .holds)
        #expect(app.change { $0.secretReads } == 0)
    }

    @Test func looksOnlyInsideTheNamedElement() async throws {
        app.add(10, "AXGroup", label: "List")
        app.add(11, "AXStaticText", value: .text("inside"), to: 10)
        app.add(12, "AXStaticText", value: .text("outside"))
        let list = try await harness.ref("List")
        #expect(try judge(.textPresent, "inside", within: list) == .holds)
        #expect(try judge(.textPresent, "outside", within: list) == .fails)
        #expect(throws: Problem.stale) { try judge(.textAbsent, "x", within: ElementRef(token: "e999")) }
        app.change { $0.replace(10, with: 13) }
        #expect(throws: Problem.stale) { try judge(.textAbsent, "x", within: list) }
    }

    @Test func aNewLabelOfTheNamedElementDoesNotEndTheCondition() async throws {
        app.add(10, "AXStaticText", label: "Saving")
        let status = try await harness.ref("Saving")
        app.change { state in state.change(10) { $0.attributes.label = "Saved" } }
        #expect(try judge(.textPresent, "Saved", within: status) == .holds)
    }

    // MARK: - Waiting

    @Test func waitingEndsAtOnceWhenTheConditionHolds() async throws {
        app.addButton(10, "Done")
        app.change { $0.refusesObservers = true }
        let waiting = try wait(.textPresent, "Done")
        let seen = try await within { try await waiting.value }
        #expect(!seen.summary.contains("Done"))
    }

    @Test func waitingLooksAgainOnlyWhenTheAppReportsAChange() async throws {
        app.add(10, "AXStaticText", value: .text("busy"))
        let waiting = try wait(.textPresent, "ready")
        try await within { [app] in await app.observed.wait() }
        // The first look has asked for the window already, so only a second one can see this.
        app.beforeNext(.match) { state in state.change(10) { $0.value = .text("ready") } }
        app.notify()
        _ = try await within { try await waiting.value }
        #expect(app.count(.match) == 2)
        #expect(app.count(.observe) == 1)
        #expect(app.observers == 0)
    }

    @Test func waitingFailsWhenTheNamedElementIsGone() async throws {
        app.add(10, "AXGroup", label: "List")
        let list = try await harness.ref("List")
        let waiting = try wait(.textAbsent, "List", within: list)
        try await within { [app] in await app.observed.wait() }
        app.change { $0.replace(10, with: 11) }
        app.notify()
        await #expect(throws: AXPerceptionError.staleElement) { try await within { try await waiting.value } }
    }

    @Test func waitingEndsItsObservationWhenCancelled() async throws {
        let waiting = try wait(.textPresent, "never")
        try await within { [app] in await app.observed.wait() }
        waiting.cancel()
        await #expect(throws: AXPerceptionError.notReadable) { try await within { try await waiting.value } }
        #expect(app.observers == 0)
    }

    @Test func waitingSurvivesAnAppThatIsBusyForAMoment() async throws {
        app.addButton(10, "Done")
        app.change { $0.failures[.attributes] = .cannotComplete }
        let waiting = try wait(.textPresent, "Done")
        _ = try await within { try await waiting.value }
        #expect(app.count(.match) == 2)
    }

    @Test func waitingGivesUpOnAnAppThatReportsNoChanges() async throws {
        app.change { $0.refusesObservers = true }
        let waiting = try wait(.textPresent, "never")
        await #expect(throws: AXPerceptionError.notReadable) { try await within { try await waiting.value } }
        #expect(app.count(.match) == AccessibilityDriver.unansweredDelays.count + 1)
    }
}
