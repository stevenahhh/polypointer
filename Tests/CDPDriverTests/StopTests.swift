import Darwin
@_spi(PermitMint) import SeatCore
import Synchronization
import Testing
@testable import CDPDriver

private let fullDrag = [
    "Input.setInterceptDrags", "mouseMoved", "mousePressed", "mouseMoved", "mouseMoved", "dragEnter", "dragOver", "drop",
    "mouseReleased", "Input.setInterceptDrags",
]

/// Gives a task that should still be waiting every chance to go on by mistake. It can only make a
/// test miss a fault, never fail without one.
private func letOthersRun() async { for _ in 0..<1000 { await Task.yield() } }

struct StopTests {
    @Test(arguments: 1...8)
    func aDragStoppedAtAnyEventIsCancelledAndNeverDrops(at step: Int) async throws {
        let harness = try await Harness()
        let result = try await harness.perform(drag, validity: FakeValidity { $0 >= step ? .stopped : nil })
        #expect(result.error == .stopped)
        try await harness.release()
        // The first event is the pointer moving there; the second one presses.
        let sent = Array(fullDrag.prefix(step))
        let undone = switch step {
        case 1, 2: ["Input.setInterceptDrags"]
        default: ["dragCancel", "mouseReleased", "Input.setInterceptDrags"]
        }
        #expect(harness.browser.input == sent + undone)
        #expect(harness.browser.input.contains("drop") == (step == 8))
    }

    /// The stated QA case: "stop all" between dragEnter and drop.
    @Test func aStopBetweenEnterAndDropCancels() async throws {
        let harness = try await Harness()
        let validity = FakeValidity()
        harness.browser.after { if $0.name == "dragEnter" { validity.stop() } }
        #expect(try await harness.perform(drag, validity: validity).error == .stopped)
        try await harness.release()
        #expect(!harness.browser.input.contains("drop"))
        #expect(harness.browser.input.contains("dragCancel"))
    }

    @Test func aDragThatFailsIsCancelledToo() async throws {
        let failures: [@Sendable (FakeBrowser) -> Void] = [
            { $0.on { $0.name == "dragOver" ? .error(-32000, "Internal error") : nil } },
            { browser in
                let checks = Mutex(0)
                // The drop target vanishes: the third check is the one before the drop.
                browser.onRead { name, _ in
                    name == "confirm" && checks.withLock({ $0 += 1; return $0 }) == 3 ? .result(["problem": "stale"]) : nil
                }
            },
        ]
        for fail in failures {
            let harness = try await Harness()
            fail(harness.browser)
            #expect(try await harness.perform(drag).isUncertain)
            try await harness.release()
            #expect(harness.browser.input.contains("dragCancel") && !harness.browser.input.contains("drop"))
        }
    }

    @Test func aPageThatStartsNoDragIsLetGo() async throws {
        let harness = try await Harness()
        harness.browser.on { $0.name == "mouseMoved" ? .result([:]) : nil }
        let isLastMove = { @Sendable [browser = harness.browser] (command: FakeBrowser.Command) in
            command.name == "mouseMoved" && browser.input.filter { $0 == "mouseMoved" }.count == 3
        }
        let result = try await harness.letTimePass(after: isLastMove) { try await harness.perform(drag) }
        #expect(result.isUncertain)
        try await harness.release()
        #expect(harness.browser.input.suffix(3) == ["dragCancel", "mouseReleased", "Input.setInterceptDrags"])
    }

    @Test func aPressIsReleasedOutsideOfThePage() async throws {
        let harness = try await Harness()
        #expect(try await harness.perform(.click(Fixture.point), validity: FakeValidity { $0 == 3 ? .stopped : nil }).error == .stopped)
        try await harness.release()
        let release = try #require(harness.browser.commands.last { $0.name == "mouseReleased" })
        #expect(release.params["x"] == -10 && release.params["y"] == -10)
    }

    @Test func aHeldKeyIsReleased() async throws {
        let harness = try await Harness()
        let result = try await harness.perform(.pressKey(KeyPress(key: "a")), validity: FakeValidity { $0 == 2 ? .stopped : nil })
        #expect(result.error == .stopped)
        try await harness.release()
        #expect(harness.browser.input == ["keyDown", "keyUp"])
    }

    @Test func releasingAgainDoesNothing() async throws {
        let harness = try await Harness()
        _ = try await harness.perform(drag, validity: FakeValidity { $0 == 6 ? .stopped : nil })
        try await harness.release()
        let count = harness.browser.commands.count
        try await harness.release()
        try await harness.release(Fixture.otherSeat)
        #expect(harness.browser.commands.count == count)
    }

    /// The release comes from another task, right after an event was allowed and before it is sent.
    @Test func anEventAllowedBeforeTheReleaseIsNotSentAfterIt() async throws {
        let harness = try await Harness()
        let held = harness.host.held
        let page = try await harness.driver.page(of: Fixture.window, rebinding: false, until: harness.clock.now + .seconds(5))
        let gesture = held.begin(seat: Fixture.seat, on: page)
        let validity = FakeValidity { _ in
            held.end(gesture)
            return nil
        }
        let permit = ActionPermit(
            seat: Fixture.seat, window: Fixture.window, guardPlan: .verifyOnly, epoch: 0,
            deadline: harness.clock.now + .seconds(5), textsMustBeUnchanged: false, validity: validity
        )
        #expect(throws: ActionError.stopped) {
            _ = try held.post("Input.dispatchMouseEvent", ["type": "mousePressed"], holding: .button, by: gesture, .notCompared, permit: permit)
        }
        try await harness.release()
        #expect(harness.browser.input.isEmpty)
    }

    @Test func aReleaseReturnsOnlyWhenTheBrowserConfirmedIt() async throws {
        let harness = try await Harness()
        let asked = Signal()
        harness.browser.on { command in
            guard command.name == "mouseReleased" else { return nil }
            asked.fire()
            return .silence
        }
        _ = try await harness.perform(.click(Fixture.point), validity: FakeValidity { $0 == 3 ? .stopped : nil })
        let isReleased = Mutex(false)
        let release = Task {
            await harness.driver.releaseAll(seat: Fixture.seat)
            isReleased.withLock { $0 = true }
        }
        try await within { await asked.wait() }
        await letOthersRun()
        #expect(!isReleased.withLock { $0 })
        // A page that is gone holds nothing.
        harness.browser.emit("Inspector.targetCrashed", toSessionsOf: "PAGE-1")
        try await within { await release.value }
    }

    @Test func aLostConnectionIsReplacedToCancelTheDrag() async throws {
        let harness = try await Harness()
        harness.browser.on { $0.name == "dragOver" ? .drop : nil }
        #expect(try await harness.perform(drag).isUncertain)
        try await harness.release()
        let cancel = try #require(harness.browser.commands.last { $0.name == "dragCancel" })
        let over = try #require(harness.browser.commands.last { $0.name == "dragOver" })
        #expect(cancel.connection != over.connection)
    }

    @Test func inputThatCannotBeReleasedIsNotReportedAsReleased() async throws {
        let harness = try await Harness()
        harness.browser.on { [browser = harness.browser] command in
            guard command.name == "dragOver" else { return nil }
            browser.refuseConnections()
            return .drop
        }
        #expect(try await harness.perform(drag).isUncertain)
        let isReleased = Mutex(false)
        let release = Task {
            await harness.driver.releaseAll(seat: Fixture.seat)
            isReleased.withLock { $0 = true }
        }
        try await within { await harness.browser.refused.wait() }
        await letOthersRun()
        #expect(!isReleased.withLock { $0 })
        // The end of the browser is the end of everything it held.
        harness.host.exited(getpid())
        try await within { await release.value }
    }

    @Test func seatsAreReleasedIndependently() async throws {
        let harness = try await Harness()
        let page = try await harness.driver.page(of: Fixture.window, rebinding: false, until: harness.clock.now + .seconds(5))
        let first = harness.host.held.begin(seat: Fixture.seat, on: page), other = harness.host.held.begin(seat: Fixture.otherSeat, on: page)
        _ = try harness.host.held.prepare("Input.setInterceptDrags", ["enabled": true], holding: .interception, by: first)
        try await harness.release()
        #expect(throws: ActionError.stopped) { _ = try harness.host.held.prepare("X", [:], holding: .nothing, by: first) }
        #expect(throws: Never.self) { _ = try harness.host.held.prepare("X", [:], holding: .nothing, by: other) }
    }
}
