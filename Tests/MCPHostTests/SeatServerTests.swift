import Foundation
import MCP
import SeatCore
import SeatEngine
import Testing
@testable import MCPHost

@Suite struct SeatServerTests {
    // MARK: Seats and leases

    @Test func twoClientsGetTheirOwnSeatsAndOneWindowHasOneOwner() async throws {
        let backend = FakeBackend()
        let host = try await Host(backend: backend)
        let first = try await host.seated(FakeCatalog.first)
        let second = try await host.seated()

        #expect(try await second.lease(FakeCatalog.first)["error"] == "held_by_another_agent")
        #expect(try await second.lease(FakeCatalog.second)["error"] == nil)
        #expect(try await first.click()["outcome"] == "done")
        #expect(try await second.click()["outcome"] == "done")

        let seen = backend.seen.value
        #expect(seen.map(\.window) == [FakeCatalog.first, FakeCatalog.second])
        #expect(seen[0].seat != seen[1].seat)
        try await host.stop()
    }

    @Test func theNumberOfOpenConnectionsIsToldAfterEveryChange() async throws {
        let counts = Watched<[Int]>([])
        let host = try await Host(connectionsChanged: { number in counts.update { $0.append(number) } })
        let client = try await host.seated()
        try await counts.wait { $0 == [1] }
        try await client.leave()
        try await counts.wait { $0 == [1, 0] }
        try await host.stop()
    }

    @Test func disconnectReleasesTheLease() async throws {
        let host = try await Host()
        let first = try await host.seated(FakeCatalog.first)
        let second = try await host.seated()
        try await first.leave()
        #expect(try await second.lease(FakeCatalog.first)["error"] == nil)
        try await host.stop()
    }

    @Test func racingConnectionsGetOneLease() async throws {
        let host = try await Host()
        let clients = [try await host.seated(), try await host.seated(), try await host.seated()]
        let calls = try clients.map { ($0, try $0.startCall("window_lease", ["window_id": 10])) }
        var errors: [Value?] = []
        for (client, id) in calls { errors.append(try await client.result(id)["error"]) }
        #expect(errors.count { $0 == nil } == 1)
        #expect(errors.count { $0 == "held_by_another_agent" } == 2)
        try await host.stop()
    }

    /// Neither the list nor the answer to a lease tells a hidden window from one that does not exist.
    @Test func windowsOfDeniedAndUnidentifiedAppsDoNotExistForAnAgent() async throws {
        let host = try await Host()
        let client = try await host.seated(FakeCatalog.first)
        let listed = try await client.call("windows_list")
        let ids = listed["windows"]?.arrayValue?.compactMap { $0.objectValue?["window_id"] }
        #expect(ids == [.int(Int(FakeCatalog.first.windowID)), .int(Int(FakeCatalog.second.windowID))])
        #expect(Set(listed.keys) == ["windows"])

        let missing = try await client.lease(WindowRef(pid: 1, windowID: 99))
        #expect(missing["error"] == "window_gone")
        for hidden in [FakeCatalog.passwords, FakeCatalog.nameless] {
            #expect(try await client.lease(hidden) == missing)
        }
        // The refused lease took nothing away.
        #expect(try await client.click()["outcome"] == "done")
        for word in ["Vault", "Ghost", "keychain"] { #expect(!client.said(word)) }
        try await host.stop()
    }

    @Test(arguments: ["com.apple.keychainaccess", nil] as [String?])
    func aLeaseIsWorthNothingOnceItsAppIsDeniedOrUnidentified(_ identifier: String?) async throws {
        let backend = FakeBackend(), observer = FakeObserver()
        let host = try await Host(backend: backend, observer: observer)
        let client = try await host.seated(FakeCatalog.first)
        #expect(try await client.click()["outcome"] == "done")
        host.catalog.reidentify(as: identifier)
        let missing = try await client.lease(WindowRef(pid: 1, windowID: 99))
        let point: Value = ["x": 1, "y": 1]
        let calls: [(String, Value)] = [
            ("observe", [:]), ("wait_for", ["condition": ["kind": "text_present", "text": "Saved"]]),
            ("click", ["target": point]), ("type_text", ["text": "a"]), ("press_key", ["key": "a"]),
            ("scroll", ["target": point]), ("drag", ["from": point, "to": point, "kind": "html5"]),
        ]
        for (tool, arguments) in calls {
            var answer = try await client.call(tool, arguments)
            answer["earlier_receipts"] = nil
            #expect(answer == missing, "\(tool)")
        }
        #expect(backend.seen.value.count == 1)
        #expect(!observer.started.value)
        try await host.stop()
    }

    @Test(arguments: [true, false])
    func anActionStoppedByADenialLooksLikeOneInAClosedWindow(_ denied: Bool) async throws {
        let started = Signal(), resume = Signal()
        let host = try await Host(backend: FakeBackend(script: FakeBackend.pausing(started, resume)))
        let client = try await host.seated(FakeCatalog.first)
        let action = try client.startCall("click", .object(TestClient.clickArguments))
        try await started.wait()
        let ending = Task {
            if denied {
                await host.app.endLeaseIfDenied(LeaseCandidate(window: FakeCatalog.first, bundleIdentifier: "com.apple.keychainaccess"))
            } else {
                await host.app.engine.windowClosed(FakeCatalog.first)
            }
        }
        let receipt = try await client.result(action)
        #expect(receipt["outcome"] == "stopped")
        #expect(receipt["reason"] == "window_gone")
        resume.fire()
        _ = try await within { await ending.value }
        try await host.stop()
    }

    @Test(arguments: [
        (.windowNotVisible, "window_not_visible"), (.notReadable, "not_readable"), (.notCapturable, "not_capturable"),
        (.picturesUsedUp, "pictures_used_up"), (.windowOnOtherSpace, "window_on_other_space"),
        (.noElements, "no_elements"), (.indistinctElement, "indistinct_element"), (.windowTooLarge, "window_too_large"),
    ] as [(PerceptionError, String)])
    func aWindowThatCannotBeReadSaysWhyAndHasNoImage(_ failure: PerceptionError, _ code: String) async throws {
        let image = ObservedImage(data: Data([1]), mimeType: "image/png", scale: 2)
        let host = try await Host(observer: FakeObserver(image: image, failure: failure))
        let client = try await host.seated(FakeCatalog.first)
        let answer = try await client.call("observe", ["include_image": true])
        #expect(answer["error"] == .string(code))
        #expect(answer["image_pixels_per_point"] == nil)
        try await host.stop()
    }

    @Test(arguments: [
        ("click", ["target": ["element": "e1"]], true), ("press_key", ["key": "a"], true),
        ("drag", ["from": ["element": "e1"], "to": ["element": "e2"], "kind": "html5"], true),
        ("press_key", ["key": "a", "expect": ["kind": "text_present", "text": "x"]], false), ("type_text", ["text": "a"], false),
    ] as [(String, Value, Bool)])
    func anUncertainReceiptNamesExpectWhereItWasLeftOut(_ tool: String, _ arguments: Value, _ isAdvised: Bool) async throws {
        let host = try await Host(backend: FakeBackend(kind: .cdp, script: { permit throws(ActionError) in
            try permit.authorize(texts: .compared)
            return Delivery(proof: .unverified(Observation("nothing changed")), guardReport: .clean)
        }))
        let client = try await host.seated(FakeCatalog.first)
        let receipt = try await client.call(tool, arguments)
        #expect(receipt["outcome"] == "uncertain")
        #expect((receipt["advice"]?.stringValue?.contains("'expect'") == true) == isAdvised)
        try await host.stop()
    }

    @Test(arguments: [
        (["target": ["element": "e1"]], "stale_element"), (["target": ["x": 1, "y": 1]], "target_unknown"),
    ] as [(Value, Value)])
    func onlyAnAgentThatNamedAnElementIsToldToObserveAgain(_ arguments: Value, _ reason: Value) async throws {
        let host = try await Host(backend: FakeBackend(script: { _ throws(ActionError) in throw .notDispatched(.staleElement) }))
        let client = try await host.seated(FakeCatalog.first)
        #expect(try await client.call("click", arguments)["reason"] == reason)
        try await host.stop()
    }

    /// An empty list would say that the window has no elements.
    @Test func elementsThatNobodyCanReadAreMissingAndNotEmpty() async throws {
        let host = try await Host(observer: FakeObserver(readsElements: false))
        let client = try await host.seated(FakeCatalog.first)
        let answer = try await client.call("observe")
        #expect(answer["elements"] == nil)
        #expect(answer["elements_missing"] == "no_elements")
        try await host.stop()
    }

    @Test(arguments: [(nil, nil), (.sheet, "sheet"), (.dialog, "dialog")] as [(WindowBlocker?, Value?)])
    func observeSaysWhatBlocksTheWindow(blocker: WindowBlocker?, told: Value?) async throws {
        let host = try await Host(observer: FakeObserver(blocker: blocker))
        let client = try await host.seated(FakeCatalog.first)
        #expect(try await client.call("observe")["blocked_by"] == told)
        try await host.stop()
    }

    @Test func whatWasReadIsDroppedWhenTheAppWasDeniedDuringTheRead() async throws {
        let observer = FakeObserver()
        let host = try await Host(observer: observer)
        let client = try await host.seated(FakeCatalog.first)
        observer.duringRead { [catalog = host.catalog] in catalog.reidentify(as: "com.apple.keychainaccess") }
        let answer = try await client.call("observe")
        #expect(answer["error"] == "window_gone")
        #expect(answer["elements"] == nil)
        try await host.stop()
    }

    @Test func theEnginesRefusalOfAHiddenWindowSaysNoMore() {
        for error in [LeaseError.denied, .unidentifiedApp] {
            #expect(ToolProblem(error).code == ToolProblem.windowGone.code)
            #expect(ToolProblem(error).message == ToolProblem.windowGone.message)
        }
    }

    @Test func aFifthClientIsRefusedUntilASeatIsFree() async throws {
        let host = try await Host()
        var clients: [TestClient] = []
        for _ in 0..<4 { clients.append(try await host.seated()) }
        let fifth = try host.client()
        #expect(try await fifth.refusal() == "All 4 seats are in use.")
        try await fifth.ended()

        try await clients[0].leave()
        _ = try await host.seated(FakeCatalog.first)
        try await host.stop()
    }

    // MARK: Receipts

    @Test func anUnprovenEffectIsReportedAsUncertain() async throws {
        let backend = FakeBackend(script: { permit throws(ActionError) in
            try permit.authorize(texts: .compared)
            throw .dispatchedUnverified(Observation("no change seen"))
        })
        let host = try await Host(backend: backend)
        let client = try await host.seated(FakeCatalog.first)
        let receipt = try await client.click()
        #expect(receipt["outcome"] == "uncertain")
        #expect(receipt["observed"] == "no change seen")
        #expect(receipt["may_have_taken_effect"] == true)
        try await host.stop()
    }

    @Test func aStoppedActionReportsPostedEventsAndHeldInput() async throws {
        let started = Signal(), never = Signal()
        let backend = FakeBackend(release: { await never.hold() }, script: FakeBackend.pausing(started, never))
        let host = try await Host(backend: backend)
        let client = try await host.seated(FakeCatalog.first)
        let id = try client.startCall("click", .object(TestClient.clickArguments))
        try await started.wait()
        try await within { await host.app.stopAll() }
        try await host.clock.expire(EngineLimits().releaseTimeout)

        let receipt = try await client.result(id)
        #expect(receipt["outcome"] == "stopped")
        #expect(receipt["reason"] == "stopped_by_person")
        #expect(receipt["events_posted"] == 1)
        #expect(receipt["may_have_taken_effect"] == true)
        #expect(receipt["unreleased_input"] == ["accessibility"])
        #expect(try await client.response(id)["result"]?.objectValue?["isError"] == true)
    }

    @Test func aPersonInTheWindowAndAnUnknownPlaceAreToldApart() async throws {
        let host = try await Host()
        let client = try await host.seated(FakeCatalog.first)
        host.focus.move(to: .window(FakeCatalog.first))
        #expect(try await client.click()["reason"] == "would_divert_human_input")
        host.focus.move(to: .unknown(frontApp: FakeCatalog.first.pid))
        let refused = try await client.click()
        #expect(refused["outcome"] == "refused")
        #expect(refused["reason"] == "person_focus_unknown")
        try await host.stop()
    }

    @Test func losingTrackOfThePersonStopsAnActionAndSaysSo() async throws {
        let started = Signal(), resume = Signal()
        let host = try await Host(backend: FakeBackend(script: FakeBackend.pausing(started, resume)))
        let client = try await host.seated(FakeCatalog.first)
        let id = try client.startCall("click", .object(TestClient.clickArguments))
        try await started.wait()
        host.focus.move(to: .unknown(frontApp: nil))
        resume.fire()
        let receipt = try await client.result(id)
        #expect(receipt["outcome"] == "stopped")
        #expect(receipt["reason"] == "person_focus_unknown")
        #expect(receipt["events_posted"] == 1)
        #expect(receipt["may_have_taken_effect"] == true)
        try await host.stop()
    }

    @Test func cancellingACallStopsItsAction() async throws {
        let started = Signal(), never = Signal()
        let host = try await Host(backend: FakeBackend(script: FakeBackend.pausing(started, never)))
        let client = try await host.seated(FakeCatalog.first)
        let id = try client.startCall("click", .object(TestClient.clickArguments))
        try await started.wait()
        try client.cancel(id)
        try await host.events.wait { events in
            events.contains { if case .finished(let receipt) = $0 { receipt.outcome == .stopped(.cancelled, eventsPosted: 1) } else { false } }
        }
        try await host.stop()
    }

    @Test func theReceiptOfACancelledActionComesWithTheNextResult() async throws {
        let started = Signal(), never = Signal()
        let host = try await Host(backend: FakeBackend(script: FakeBackend.pausing(started, never)))
        let engine = host.app.engine
        let seat = try await engine.openSeat()
        let session = SeatSession(
            seat: seat, engine: engine, denyList: try LeaseDenyList.bundled(), windows: FakeCatalog(),
            observer: FakeObserver(), clock: host.clock, limits: SeatServerLimits()
        )
        _ = try await session.call(.windowLease, ["window_id": 10])
        let action = Task { try await session.call(.click, TestClient.clickArguments, in: FakeCatalog.first) }
        try await started.wait()
        action.cancel()
        _ = try await within { try await action.value }

        // A result that was returned but never written tells the client nothing.
        _ = try await session.call(.windowsList, [:])
        let next = try await session.call(.windowsList, [:])
        let receipt = try #require(next.structuredContent?.objectValue?["earlier_receipts"]?.arrayValue?.first?.objectValue)
        #expect(receipt["outcome"] == "stopped")
        #expect(receipt["reason"] == "cancelled")
        #expect(receipt["events_posted"] == 1)
        await session.delivered(try JSONEncoder().encode(["result": Value(encoding: next)] as Value))
        let last = try await session.call(.windowsList, [:]).structuredContent?.objectValue
        #expect(last?["earlier_receipts"] == nil)
        try await host.stop()
    }

    @Test func writtenReceiptsMakeRoomForNewOnes() async throws {
        let host = try await Host()
        let client = try await host.seated(FakeCatalog.first)
        for _ in 0..<2 * SeatSession.keptReceipts { #expect(try await client.click()["outcome"] == "done") }
        try await host.stop()
    }

    /// The lease moves while a call for the first window is still being checked.
    @Test(arguments: ["click", "type_text", "observe", "wait_for"])
    func aCallNeverMovesToAWindowThatWasLeasedLater(_ tool: String) async throws {
        let backend = FakeBackend(), host = try await Host(backend: backend)
        let client = try await host.seated(FakeCatalog.first)
        let arguments: [String: Value] = [
            "click": .object(TestClient.clickArguments), "type_text": ["text": "for the first window"], "observe": [:],
            "wait_for": ["condition": ["kind": "text_present", "text": "Saved"]],
        ]
        let checking = Signal(), resume = Signal()
        host.catalog.duringListing {
            checking.fire()
            await resume.hold()
        }
        let call = try client.startCall(tool, #require(arguments[tool]))
        try await checking.wait()
        host.catalog.duringListing {}
        #expect(try await client.lease(FakeCatalog.second)["leased_window_id"] == 11)
        resume.fire()
        let answer = try await client.result(call)
        #expect(answer["reason"] ?? answer["error"] == "lease_lost")
        #expect(answer["elements"] == nil)
        #expect(backend.seen.value.isEmpty)
        #expect(try await client.click()["outcome"] == "done")
        #expect(backend.seen.value.map(\.window) == [FakeCatalog.second])
        try await host.stop()
    }

    /// The later request overtook the earlier one before the session saw either.
    @Test(arguments: [SeatTool.click, .observe, .waitFor])
    func aCallThatWasOvertakenByALeaseIsRefused(_ tool: SeatTool) async throws {
        let backend = FakeBackend(), observer = FakeObserver(), host = try await Host(backend: backend)
        let engine = host.app.engine
        let session = SeatSession(
            seat: try await engine.openSeat(), engine: engine, denyList: try LeaseDenyList.bundled(), windows: host.catalog,
            observer: observer, clock: host.clock, limits: SeatServerLimits()
        )
        _ = try await session.call(.windowLease, ["window_id": 11])
        let arguments: [String: Value] = switch tool {
        case .click: TestClient.clickArguments
        case .waitFor: ["condition": ["kind": "text_present", "text": "Saved"]]
        default: [:]
        }
        let answer = try await session.call(tool, arguments, in: FakeCatalog.first).structuredContent?.objectValue
        #expect(answer?["reason"] ?? answer?["error"] == "lease_lost")
        #expect(backend.seen.value.isEmpty)
        #expect(!observer.started.value)
        try await host.stop()
    }

    /// An action that is still being checked when the session ends must not reach the engine: its
    /// receipt would come after the last report, and nobody would be told.
    @Test func anActionThatHasNotReachedTheEngineWhenTheSessionEndsNeverDoes() async throws {
        let host = try await Host()
        let engine = host.app.engine, seat = try await engine.openSeat()
        let session = SeatSession(
            seat: seat, engine: engine, denyList: try LeaseDenyList.bundled(), windows: host.catalog,
            observer: FakeObserver(), clock: host.clock, limits: SeatServerLimits()
        )
        _ = try await session.call(.windowLease, ["window_id": 10])
        let checking = Signal(), resume = Signal()
        host.catalog.duringListing {
            checking.fire()
            await resume.hold()
        }
        let action = Task { try await session.call(.click, TestClient.clickArguments, in: FakeCatalog.first) }
        try await checking.wait()
        await engine.closeSeat(seat)
        try await within { await session.finish() }
        resume.fire()
        let answer = try await within { try await action.value }.structuredContent?.objectValue
        #expect(answer?["error"] == "seat_closed")
        #expect(await session.undeliveredFields.isEmpty)
        try await host.stop()
    }

    @Test func aSessionEndsOnlyWithTheReceiptOfItsRunningAction() async throws {
        let started = Signal(), resume = Signal()
        let host = try await Host(backend: FakeBackend(script: FakeBackend.pausing(started, resume)))
        let engine = host.app.engine
        let session = SeatSession(
            seat: try await engine.openSeat(), engine: engine, denyList: try LeaseDenyList.bundled(), windows: FakeCatalog(),
            observer: FakeObserver(), clock: host.clock, limits: SeatServerLimits()
        )
        _ = try await session.call(.windowLease, ["window_id": 10])
        let action = Task { try await session.call(.click, TestClient.clickArguments, in: FakeCatalog.first) }
        try await started.wait()
        let ending = Task {
            await session.finish()
            return await session.undeliveredFields
        }
        // The session refuses calls once it is ending.
        try await within {
            while try await session.call(.windowsList, [:]).structuredContent?.objectValue?["error"] != "seat_closed" {}
        }
        resume.fire()
        #expect(try await within { await ending.value }["earlier_receipts"]?.arrayValue?.count == 1)
        _ = try await within { try await action.value }
        try await host.stop()
    }

    @Test func actionsAreRefusedBeforeAReceiptWouldBeDropped() async throws {
        let backend = FakeBackend()
        let host = try await Host(backend: backend)
        let engine = host.app.engine
        let session = SeatSession(
            seat: try await engine.openSeat(), engine: engine, denyList: try LeaseDenyList.bundled(), windows: FakeCatalog(),
            observer: FakeObserver(), clock: host.clock, limits: SeatServerLimits()
        )
        _ = try await session.call(.windowLease, ["window_id": 10])
        for _ in 0..<SeatSession.keptReceipts { _ = try await session.call(.click, TestClient.clickArguments, in: FakeCatalog.first) }
        let refused = try await session.call(.click, TestClient.clickArguments, in: FakeCatalog.first).structuredContent?.objectValue
        #expect(refused?["error"] == "receipts_pending")
        #expect(refused?["earlier_receipts"]?.arrayValue?.count == SeatSession.keptReceipts)
        #expect(backend.seen.value.count == SeatSession.keptReceipts)
        try await host.stop()
    }

    @Test func aClosingSeatReportsHeldInputAndTheInterruptedAction() async throws {
        let started = Signal(), never = Signal()
        let backend = FakeBackend(release: { await never.hold() }, script: FakeBackend.pausing(started, never))
        let host = try await Host(backend: backend)
        let client = try await host.seated(FakeCatalog.first)
        _ = try client.startCall("click", .object(TestClient.clickArguments))
        try await started.wait()
        client.endInput()
        // The action and the closing seat each wait for the release, one after the other or together.
        let timeouts = host.clock.keepExpiring(EngineLimits().releaseTimeout)
        defer { timeouts.cancel() }

        let report = try await client.message { $0["method"] == "notifications/message" }
        let data = try #require(report["params"]?.objectValue?["data"]?.objectValue)
        #expect(data["event"] == "seat_closed")
        #expect(data["unreleased_input"] == ["accessibility"])
        let receipt = try #require(data["earlier_receipts"]?.arrayValue?.first?.objectValue)
        #expect(receipt["outcome"] == "stopped")
        #expect(receipt["events_posted"] == 1)
        try await client.ended()

        let next = try await host.seated()
        #expect(try await next.lease(FakeCatalog.first)["error"] == "input_not_released")
    }

    // MARK: What an agent cannot do

    @Test func reconnectingDoesNotResumeAfterStop() async throws {
        let backend = FakeBackend()
        let host = try await Host(backend: backend)
        let before = try await host.seated(FakeCatalog.first)
        try await within { await host.app.stopAll() }
        #expect(try await before.click()["reason"] == "stopped_by_person")
        try await before.leave()

        let after = try await host.seated()
        #expect(try await after.lease(FakeCatalog.first)["error"] == "stopped")
        #expect(try await after.click()["reason"] == "stopped_by_person")
        #expect(backend.seen.value.isEmpty)
        try await within { await host.app.resume() }
        #expect(try await after.lease(FakeCatalog.first)["leased_window_id"] == .int(Int(FakeCatalog.first.windowID)))
        #expect(try await after.click()["outcome"] == "done")
        try await host.stop()
    }

    @Test func anAgentLearnsWhenThePersonWasNotAskedAgain() async throws {
        for (answer, asked) in [(ConfirmationAnswer.denied, Value?.none), (.deniedBefore, false)] {
            let host = try await Host(risk: .risky, answer: answer), client = try await host.seated(FakeCatalog.first)
            let receipt = try await client.click()
            #expect(receipt["outcome"] == "denied" && receipt["reason"] == "risky_action" && receipt["person_asked"] == asked)
            try await host.stop()
        }
    }

    @Test func anAgentCanRaiseTheRiskButNeverLowerIt() async throws {
        let backend = FakeBackend()
        let safe = try await Host(backend: backend)
        let raising = try await safe.seated(FakeCatalog.first)
        #expect(try await raising.click(["risky": true])["reason"] == "risky_action")

        let risky = try await Host(backend: backend, risk: .risky)
        let lowering = try await risky.seated(FakeCatalog.first)
        #expect(try await lowering.click(["risky": false])["reason"] == "risky_action")
        #expect(backend.seen.value.isEmpty)
        try await safe.stop()
        try await risky.stop()
    }

    @Test(arguments: [
        ["guard_plan": "takeOverPointer"], ["window_id": 11], ["resume": true], ["risky": "no"],
        ["target": ["x": 1]], ["target": ["element": "e1", "x": 1, "y": 2]], ["expect": "Saved"],
        ["target": ["element": "e1", "button": "right"]],
        ["expect": ["text": "Saved"]], ["expect": ["kind": "text_matches", "text": "Saved"]],
        ["expect": ["kind": "text_present"]], ["expect": ["kind": "text_absent", "text": ""]],
        ["expect": ["kind": "text_present", "text": "Saved", "within": ""]],
        ["expect": ["kind": "text_present", "text": "Saved", "ignore_case": true]],
    ] as [[String: Value]])
    func undeclaredOrMalformedArgumentsAreRefused(_ extra: [String: Value]) async throws {
        let backend = FakeBackend()
        let host = try await Host(backend: backend)
        let client = try await host.seated(FakeCatalog.first)
        let arguments = TestClient.clickArguments.merging(extra) { _, new in new }
        #expect(try await client.errorCode("click", .object(arguments)) == -32602)
        #expect(backend.seen.value.isEmpty)
        try await host.stop()
    }

    @Test func theToolsAreExactlyTheAgreedOnes() async throws {
        let host = try await Host()
        let client = try await host.seated()
        let listed = try await client.response(client.request("tools/list"))["result"]?.objectValue?["tools"]?.arrayValue
        #expect(listed?.compactMap { $0.objectValue?["name"]?.stringValue } == [
            "windows_list", "window_lease", "observe", "click", "type_text", "press_key", "scroll", "drag", "wait_for",
        ])
        try await host.stop()
    }

    @Test func argumentsReachTheEngineUnchanged() async throws {
        let backend = FakeBackend()
        let host = try await Host(backend: backend)
        let client = try await host.seated(FakeCatalog.first)
        let point: Value = ["x": 3, "y": 4.5]
        _ = try await client.call("click", ["target": point, "expect": ["kind": "text_present", "text": "Saved"]])
        _ = try await client.call("type_text", ["text": "hello", "target": ["element": "e1"]])
        _ = try await client.call("press_key", ["key": "s", "modifiers": ["command", "shift"], "expect": [
            "kind": "text_absent", "text": "Draft", "within": "e9",
        ]])
        _ = try await client.call("scroll", ["target": point, "dy": -20])
        let from = Target.point(WindowPoint(x: 3, y: 4.5))
        #expect(backend.seen.value.map(\.intent) == [
            .click(from, expect: Condition(.textPresent, text: "Saved")),
            .typeText("hello", into: .element(ElementRef(token: "e1"))),
            .pressKey(KeyPress(key: "s", modifiers: [.command, .shift]), expect: Condition(.textAbsent, text: "Draft", within: ElementRef(token: "e9"))),
            .scroll(from, dx: 0, dy: -20),
        ])
        // The engine offers an HTML5 drag only to the browser and takeover routes, absent here.
        let drag = try await client.call("drag", ["from": point, "to": ["element": "e2"], "kind": "html5", "expect": ["kind": "text_present", "text": "Saved"]])
        #expect(drag["action"] == "html5Drag")
        #expect(drag["reason"] == "no_backend")
        try await host.stop()
    }

    /// Without Shift it is the same command, and "Cmd+S" is a usual way to write it. Without Command it is a capital.
    @Test func aCapitalLetterWithCommandIsTheKeyWithoutShift() async throws {
        let backend = FakeBackend()
        let host = try await Host(backend: backend)
        let client = try await host.seated(FakeCatalog.first)
        let presses: [(String, [KeyModifier], String)] = [
            ("S", [.command], "s"), ("C", [.command], "c"), ("Z", [.command, .option], "z"), ("S", [.command, .shift], "S"), ("S", [], "S"),
            ("Ы", [.command], "Ы"), ("Return", [.command], "Return"),
        ]
        for (key, modifiers, _) in presses {
            _ = try await client.call("press_key", ["key": .string(key), "modifiers": .array(modifiers.map { .string("\($0)") })])
        }
        #expect(backend.seen.value.map(\.intent) == presses.map { .pressKey(KeyPress(key: $0.2, modifiers: Set($0.1))) })
        try await host.stop()
    }

    // MARK: Reading windows

    @Test func waitForReturnsWhenTheConditionHolds() async throws {
        let gate = Signal()
        let observer = FakeObserver(gate: gate)
        let host = try await Host(observer: observer)
        let client = try await host.seated(FakeCatalog.first)
        let id = try client.startCall("wait_for", ["condition": ["kind": "text_present", "text": "Saved"]])
        try await observer.started.wait()
        gate.fire()
        let result = try await client.result(id)
        #expect(result["met"] == true)
        #expect(result["observed"] == "the condition holds")
        try await host.stop()
    }

    @Test func waitForEndsAtItsTimeoutEvenWhenTheObserverHangs() async throws {
        let host = try await Host(observer: FakeObserver(gate: Signal()))
        let client = try await host.seated(FakeCatalog.first)
        let id = try client.startCall("wait_for", ["condition": ["kind": "text_present", "text": "Saved"], "timeout_seconds": 7])
        try await host.clock.expire(.seconds(7))
        #expect(try await client.result(id)["met"] == false)
        #expect(try await client.errorCode("wait_for", ["condition": ["kind": "text_present", "text": "Saved"], "timeout_seconds": 61]) == -32602)
        #expect(try await client.errorCode("wait_for", ["condition": "Saved"]) == -32602)
        #expect(try await client.errorCode("wait_for", [:]) == -32602)
        try await host.stop()
    }

    @Test(arguments: [("wait_for", ["condition": ["kind": "text_present", "text": "Saved"]]), ("observe", [:])] as [(String, Value)])
    func aReadEndsWithTheLeaseAndReturnsNothing(_ tool: String, _ arguments: Value) async throws {
        let observer = FakeObserver(gate: Signal())
        let host = try await Host(observer: observer)
        let client = try await host.seated(FakeCatalog.first)
        let id = try client.startCall(tool, arguments)
        try await observer.started.wait()
        try await within { await host.app.engine.windowClosed(FakeCatalog.first) }
        #expect(try await client.result(id)["error"] == "lease_lost")
        #expect(try await client.call(tool, arguments)["error"] == "lease_lost")
        try await host.stop()
    }

    @Test func whatWasReadIsDroppedWhenTheLeaseEndedDuringTheRead() async throws {
        let observer = FakeObserver()
        let host = try await Host(observer: observer)
        let client = try await host.seated()
        let engine = host.app.engine
        observer.duringRead { await engine.windowClosed(FakeCatalog.first) }
        for _ in 0..<50 {
            _ = try await client.lease(FakeCatalog.first)
            let result = try await client.call("observe")
            #expect(result["error"] == "lease_lost")
            #expect(result["elements"] == nil)
        }
        try await host.stop()
    }

    @Test func aHungReadBlocksNeitherItsOwnClientNorAnother() async throws {
        let observer = FakeObserver(gate: Signal())
        let host = try await Host(observer: observer)
        let first = try await host.seated(FakeCatalog.first)
        let second = try await host.seated(FakeCatalog.second)
        let hung = try first.startCall("observe")
        try await observer.started.wait()
        #expect(try await first.click()["outcome"] == "done")
        #expect(try await second.click()["outcome"] == "done")
        try await host.clock.expire(SeatServerLimits().readTimeout)
        #expect(try await first.result(hung)["error"] == "timed_out")
        try await host.stop()
    }

    @Test func callsBeyondTheLimitAreRefused() async throws {
        let gate = Signal()
        let host = try await Host(observer: FakeObserver(gate: gate))
        let client = try await host.seated(FakeCatalog.first)
        let limit = SeatServerLimits().concurrentCalls
        let ids = try (0...limit).map { _ in try client.startCall("observe") }
        let idSet = Set(ids.map { Value.int($0) })
        let refused = try await client.message { idSet.contains($0["id"] ?? .null) }
        #expect(refused["result"]?.objectValue?["structuredContent"]?.objectValue?["error"] == "too_many_calls")
        gate.fire()
        var refusals = 0
        for id in ids where try await client.result(id)["error"] != nil { refusals += 1 }
        #expect(refusals == 1)
        try await host.stop()
    }

    @Test func textThatImitatesTheProtocolStaysData() async throws {
        let host = try await Host()
        let client = try await host.seated()
        let windows = try await client.call("windows_list")["windows"]?.arrayValue
        #expect(windows?.first?.objectValue?["title"] == .string(FakeCatalog.hostileTitle))
        #expect(client.garbage.isEmpty)
        try await host.stop()
    }

    // MARK: Broken clients

    @Test func aBatchAboveTheLimitIsAnsweredWithErrorsAndNotPerformed() async throws {
        let backend = FakeBackend()
        let host = try await Host(backend: backend)
        let client = try host.client()
        try await client.initialize(version: "2025-03-26")
        _ = try await client.lease(FakeCatalog.first)
        let ids = Array(1000...1000 + SeatServerLimits().unansweredRequests)
        try client.send(.array(ids.map { id in
            ["jsonrpc": "2.0", "id": .int(id), "method": "tools/call", "params": ["name": "click", "arguments": .object(TestClient.clickArguments)]]
        }))
        for id in ids { #expect(try await client.response(id)["error"]?.objectValue?["code"] == -32600) }
        #expect(backend.seen.value.isEmpty)
        #expect(try await client.click()["outcome"] == "done")
        try await host.stop()
    }

    @Test func malformedInputGetsAnErrorAndTheServerGoesOn() async throws {
        let host = try await Host()
        let client = try await host.seated(FakeCatalog.first)
        client.send(raw: "{\"jsonrpc\": nonsense\n")
        #expect(try await client.message { $0["error"]?.objectValue?["code"] == -32700 }["id"] == .null)
        client.send(raw: "{\"jsonrpc\":\"2.0\",\"id\":7}\n")
        #expect(try await client.response(7)["error"]?.objectValue?["code"] == -32600)
        client.send(raw: Data([0xFF, 0xFE, 0x00, 0x0A]))
        #expect(try await client.response(client.request("no/such"))["error"]?.objectValue?["code"] == -32601)
        #expect(try await client.click()["outcome"] == "done")
        try await host.stop()
    }

    @Test func anOversizedOrHalfMessageEndsOnlyItsOwnConnection() async throws {
        let host = try await Host()
        let other = try await host.seated(FakeCatalog.second)
        let oversized = try await host.seated(FakeCatalog.first)
        oversized.send(raw: Data(repeating: 0x20, count: SeatServerLimits().messageBytes + 1))
        try await oversized.ended()

        let half = try await host.seated(FakeCatalog.first)
        half.send(raw: "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/ca")
        try await half.leave()
        #expect(try await other.lease(FakeCatalog.first)["error"] == nil)
        try await host.stop()
    }

    @Test func aClientThatNeverReadsLosesItsSeat() async throws {
        let image = ObservedImage(data: Data(count: 8 << 20), mimeType: "image/png", scale: 2)
        let observer = FakeObserver(image: image)
        let host = try await Host(observer: observer)
        let client = try host.client(reading: false)
        try client.send([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]],
        ])
        _ = try client.startCall("window_lease", ["window_id": 10])
        try await host.events.wait { $0.contains { if case .leased(_, FakeCatalog.first) = $0 { true } else { false } } }
        _ = try client.startCall("observe", ["include_image": true])
        try await observer.started.wait()
        let timeouts = host.awake.keepExpiring(SeatServerLimits().sendTimeout)
        defer { timeouts.cancel() }
        try await host.closedSeats(1)
        try await host.stop()
    }

    @Test func answersPiledUpForAClientThatNeverReadsEndItsConnection() async throws {
        var limits = SeatServerLimits()
        limits.backlogBytes = 9 << 20
        let observer = FakeObserver(image: ObservedImage(data: Data(count: 8 << 20), mimeType: "image/png", scale: 2))
        let host = try await Host(observer: observer, limits: limits)
        let client = try host.client(reading: false)
        _ = try client.startCall("window_lease", ["window_id": 10])
        try await host.events.wait { $0.contains { if case .leased(_, FakeCatalog.first) = $0 { true } else { false } } }
        for _ in 0..<2 { _ = try client.startCall("observe", ["include_image": true]) }
        // The clock never moves, so only the size of the backlog can end this.
        try await host.closedSeats(1)
        try await host.stop()
    }

    @Test func aClientThatNeverReadsCannotHoldUpAStop() async throws {
        let observer = FakeObserver(image: ObservedImage(data: Data(count: 8 << 20), mimeType: "image/png", scale: 2))
        let host = try await Host(observer: observer)
        let client = try host.client(reading: false)
        _ = try client.startCall("window_lease", ["window_id": 10])
        try await host.events.wait { $0.contains { if case .leased(_, FakeCatalog.first) = $0 { true } else { false } } }
        _ = try client.startCall("observe", ["include_image": true])
        try await observer.started.wait()
        try await host.awake.sleepBegan(SeatServerLimits().sendTimeout)
        let timeouts = host.awake.keepExpiring(SeatServerLimits().closeTimeout)
        defer { timeouts.cancel() }
        try await host.stop()
    }

    // MARK: Admission

    @Test func noQuestionOpensOnceTheServerStops() async throws {
        let prompt = FakePrompt(gate: Signal())
        let approvals = LaunchApprovals(prompt: prompt, clock: ManualClock(), timeout: .seconds(60))
        await approvals.close()
        #expect(try await within { await approvals.answer(for: FakePeers.app) } == .unanswered)
        #expect(prompt.requests.value.isEmpty)
    }

    @Test func connectionsWaitingForThePersonAreLimited() async throws {
        let prompt = FakePrompt(gate: Signal())
        let host = try await Host(prompt: prompt)
        let clients = try (0...SeatServerLimits().connections).map { _ in try host.client() }
        // Which one comes last is not fixed, but exactly one is refused while the others wait.
        let refusals = Watched<[String?]>([])
        let readers = clients.map { client in
            Task {
                let refusal = try? await client.refusal()
                refusals.update { $0.append(refusal) }
            }
        }
        try await refusals.wait { !$0.isEmpty }
        #expect(refusals.value == ["Too many connections are open."])
        try await host.stop()
        for reader in readers { await reader.value }
        #expect(refusals.value.count { $0 == "Too many connections are open." } == 1)
    }

    @Test func thePersonIsAskedOncePerLaunchingApp() async throws {
        let gate = Signal()
        let prompt = FakePrompt(gate: gate)
        let host = try await Host(prompt: prompt)
        let clients = [try host.client(), try host.client()]
        try await prompt.requests.wait { !$0.isEmpty }
        #expect(prompt.requests.value.first?.app == FakePeers.app)
        #expect(prompt.requests.value.first?.cautions == LaunchRequest.Caution.allCases)
        gate.fire()
        for client in clients { try await client.initialize() }
        _ = try await host.seated()
        #expect(prompt.requests.value.count == 1)
        try await host.stop()
    }

    @Test func anUpdateStaysApprovedOnlyForASignedApp() async throws {
        func builds(_ first: LaunchIdentity, _ second: LaunchIdentity) -> [LaunchingApp] {
            [first, second].map { LaunchingApp(claimedName: "Agent", path: "/Applications/Agent.app", identity: $0) }
        }
        let signed = LaunchIdentity.team(identifier: "com.example.agent", team: "TEAM1")
        for (apps, questions) in [(builds(signed, signed), 1), (builds(.program(hash: "a1"), .program(hash: "b2")), 2)] {
            let prompt = FakePrompt()
            let approvals = LaunchApprovals(prompt: prompt, clock: ManualClock(), timeout: .seconds(60))
            for app in apps { #expect(try await within { await approvals.answer(for: app) } == .approved) }
            #expect(prompt.requests.value.count == questions)
            #expect(prompt.requests.value.allSatisfy { $0.cautions.contains(.signedAppsStayAllowedAfterAnUpdate) })
        }
    }

    @Test func aDenialHoldsForLaterConnections() async throws {
        let prompt = FakePrompt(.denied)
        let host = try await Host(prompt: prompt)
        for _ in 0..<2 {
            #expect(try await host.client().refusal() == "The person did not allow this program to connect.")
        }
        #expect(prompt.requests.value.count == 1)
        #expect(host.events.value.isEmpty)
        try await host.stop()
    }

    @Test func aPromptThatEndsWithoutAnAnswerIsNotADenial() async throws {
        let prompt = FakePrompt(.unanswered)
        let host = try await Host(prompt: prompt)
        for round in 1...2 {
            #expect(try await host.client().refusal() == "The person did not answer the connection request in time.")
            #expect(prompt.requests.value.count == round)
        }
        try await host.stop()
    }

    @Test func aProgramOnHoldIsToldThatNobodyWasAskedAndIsNotTakenForDenied() async throws {
        let prompt = FakePrompt(.onHold)
        let host = try await Host(prompt: prompt)
        let reason = "The person was not asked, because this program or others asked recently. Wait before you connect again. The person can choose this program in the Polypointer menu, under the connection requests on hold."
        for round in 1...2 {
            #expect(try await host.client().refusal() == reason)
            #expect(prompt.requests.value.count == round)
        }
        try await host.stop()
    }

    @Test func anUnansweredQuestionRefusesAndIsAskedAgain() async throws {
        let prompt = FakePrompt(gate: Signal())
        let host = try await Host(prompt: prompt)
        for round in 1...2 {
            let client = try host.client()
            try await prompt.requests.wait { $0.count == round }
            try await host.clock.expire(SeatServerLimits().promptTimeout)
            #expect(try await client.refusal() == "The person did not answer the connection request in time.")
        }
        try await host.stop()
    }

    @Test(arguments: [
        (.success(FakePeers.otherApp), "The program that started the relay has become another program."),
        (.failure(.launcherChanged), "The program that started the relay has become another program."),
        (.failure(.launcherExited), "The program that started the relay has exited."),
    ] as [(Result<LaunchingApp, PeerRefusal>, String)])
    func aLauncherThatChangedDuringTheQuestionIsRefused(_ later: Result<LaunchingApp, PeerRefusal>, _ reason: String) async throws {
        let host = try await Host(peers: FakePeers(.success(FakePeers.app), later))
        #expect(try await host.client().refusal() == reason)
        #expect(host.events.value.isEmpty)
        try await host.stop()
    }

    @Test func stoppingTheServerEndsClientsAndOpenQuestions() async throws {
        let prompt = FakePrompt(gate: Signal())
        let waiting = try await Host(prompt: prompt)
        let undecided = try waiting.client()
        try await prompt.requests.wait { !$0.isEmpty }
        try await waiting.stop()
        try await prompt.cancelled.wait()
        try await undecided.ended()

        let host = try await Host()
        let client = try await host.seated(FakeCatalog.first)
        try await host.stop()
        try await client.ended()
        try await host.closedSeats(1)
        #expect(!FileManager.default.fileExists(atPath: host.scratch.endpoint.path))
    }
}
