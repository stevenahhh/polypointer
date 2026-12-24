import CoreGraphics
@_spi(PermitMint) import SeatCore
import Testing
@testable import CDPDriver

struct IdentityTests {
    @Test func theActionMustMeetWhatTheClassifierJudged() async throws {
        for target in [Fixture.point, Target?.none] {
            let harness = try await Harness()
            let judged = try #require(await harness.driver.signals(for: target, in: Fixture.window))
            #expect(judged.label == "card")
            let intents = target == nil
                ? [Intent.pressKey(KeyPress(key: "Return")), .typeText("x", into: nil)]
                : [Intent.click(Fixture.point), .drag(from: Fixture.farPoint, to: Fixture.point, kind: .html5)]
            for intent in intents {
                harness.browser.onRead { _, _ in nil }
                _ = await harness.driver.signals(for: target, in: Fixture.window)
                harness.browser.onRead { name, _ in
                    switch name {
                    case "aim": .result(["token": "other", "judged": "other", "x": 1, "y": 1, "frame": "none", "draggable": true, "secure": false])
                    case "signals": .result(["token": "other", "role": "button"])
                    default: nil
                    }
                }
                #expect(try await harness.perform(intent).error == .notDispatched(.staleElement), "\(intent)")
            }
            #expect(harness.browser.input.isEmpty)
        }
    }

    @Test func aReferenceEndsWithItsDocument() async throws {
        let harness = try await Harness()
        let ref = try #require(try await harness.observe().elements.first?.ref)
        harness.browser.changePage { $0.loader = "LOADER-2" }
        #expect(try await harness.perform(.click(.element(ref))).error == .notDispatched(.staleElement))
        #expect(harness.browser.input.isEmpty)
        let fresh = try #require(try await harness.observe().elements.first?.ref)
        #expect(fresh != ref)
        #expect(try await harness.perform(.click(.element(fresh))).isVerified)
    }

    @Test func aReloadBetweenTheCheckAndTheActStopsTheClick() async throws {
        let harness = try await Harness()
        harness.browser.after { [browser = harness.browser] command in
            if command.name == "mouseMoved" { browser.changePage { $0.loader = "LOADER-2" } }
        }
        #expect(try await harness.perform(.click(Fixture.point)).isUncertain)
        #expect(harness.browser.input == ["mouseMoved"])
    }

    @Test func aTargetThatMovedToAnotherWindowIsRefused() async throws {
        let harness = try await Harness()
        _ = try await harness.observe()
        harness.browser.setPages([
            FakeBrowser.Page(window: 2, bounds: CGRect(x: 900, y: 50, width: 800, height: 700)),
            FakeBrowser.Page(target: "PAGE-2", title: "Other", loader: "LOADER-9"),
        ])
        #expect(try await harness.perform(.click(Fixture.point)).error == .notDispatched(.staleElement))
        #expect(await harness.driver.signals(for: Fixture.point, in: Fixture.window) == nil)
        #expect(harness.browser.input.isEmpty)
        // Looking again accepts the page that the window shows now.
        _ = try await harness.observe()
        #expect(try await harness.perform(.click(Fixture.point)).isVerified)
        #expect(harness.browser.commands.last { $0.name == "mousePressed" }?.session != nil)
    }

    @Test func aTargetThatLeavesDuringADragIsNotDroppedOn() async throws {
        let harness = try await Harness()
        harness.browser.after { [browser = harness.browser] command in
            if command.name == "dragOver" { browser.changePage { $0.window = 2 } }
        }
        #expect(try await harness.perform(drag).isUncertain)
        try await harness.release()
        #expect(harness.browser.input.suffix(4) == ["dragOver", "dragCancel", "mouseReleased", "Input.setInterceptDrags"])
        #expect(!harness.browser.input.contains("drop"))
    }

    @Test func aClosedPageOrWindowIsRefused() async throws {
        let harness = try await Harness()
        _ = try await harness.observe()
        harness.browser.setPages([])
        #expect(try await harness.perform(.click(Fixture.point)).error == .notDispatched(.staleElement))
        harness.windows.set([])
        #expect(try await harness.perform(.click(Fixture.point)).error == .notDispatched(.leaseLost))
    }

    @Test func aPageThatIsGoneIsNeverAskedForByIdentifier() async throws {
        let harness = try await Harness()
        _ = try await harness.observe()
        harness.browser.setPages([])
        _ = try await harness.perform(.click(Fixture.point))
        #expect(!harness.browser.commands.contains { $0.method == "Browser.getWindowForTarget" && $0.session == nil })
    }

    @Test func aForgottenWindowKeepsNoConnection() async throws {
        let harness = try await Harness()
        let ref = try #require(try await harness.observe().elements.first?.ref)
        let page = try await harness.driver.page(of: Fixture.window, rebinding: false, until: harness.clock.now + .seconds(5))
        harness.driver.forget(Fixture.window)
        #expect(!page.connection.isOpen)
        #expect(try await harness.perform(.click(.element(ref))).error == .notDispatched(.staleElement))
        #expect(harness.browser.input.isEmpty)
    }

    @Test func eachPageHasItsOwnConnection() async throws {
        let harness = try await Harness()
        _ = try await harness.observe()
        let page = try await harness.driver.page(of: Fixture.window, rebinding: false, until: harness.clock.now + .seconds(5))
        page.connection.close()
        // Losing the connection of the page loses neither the browser nor the binding.
        #expect(try await harness.perform(.click(Fixture.point)).isVerified)
    }
}

struct CapabilityTests {
    private let context = OfferContext(seat: Fixture.seat, window: Fixture.window, proximity: .otherApp)

    @Test func dragsAreOffWithoutTheirVerdict() async throws {
        let harness = try await Harness(verdicts: BrowserVerdicts(launch: .go))
        #expect(harness.driver.offer(drag, context: context) == nil)
        #expect(harness.driver.offer(.click(Fixture.point), context: context) == Offer())
        #expect(try await harness.perform(drag).error == .notDispatched(.unsupported))
        #expect(harness.browser.input.isEmpty)
    }

    @Test(arguments: ["Input.setInterceptDrags", "Input.dispatchDragEvent", "Input.insertText"])
    func aMissingCommandTurnsOffOnlyWhatNeedsIt(method: String) async throws {
        let browser = FakeBrowser()
        browser.on { $0.method == method ? .error(-32601, "'\(method)' wasn't found") : nil }
        let harness = try await Harness(browser: browser)
        let lost: Intent = method == "Input.insertText" ? .typeText("x", into: nil) : drag
        let kept: Intent = method == "Input.insertText" ? drag : .typeText("x", into: nil)
        #expect(try await harness.perform(lost).error == .notDispatched(.unsupported))
        #expect(browser.input.isEmpty)
        #expect(harness.driver.offer(lost, context: context) == nil)
        #expect(harness.driver.offer(kept, context: context) != nil)
        #expect(try await harness.perform(kept).isVerified)
    }

    @Test func anotherWindowOfTheSameBrowserIsADisturbance() async throws {
        let harness = try await Harness()
        let near = OfferContext(seat: Fixture.seat, window: Fixture.window, proximity: .sameApp)
        #expect(harness.driver.offer(.click(Fixture.point), context: near) == Offer(disturbances: [.keyWindow]))
        let foreign = OfferContext(seat: Fixture.seat, window: WindowRef(pid: 1, windowID: 41), proximity: .otherApp)
        #expect(harness.driver.offer(.click(Fixture.point), context: foreign) == nil)
    }

    @Test func anOfferIsAnsweredWhileAnActionAndAReleaseHang() async throws {
        let harness = try await Harness()
        let pressed = Signal()
        harness.browser.on { command in
            guard command.name.hasPrefix("mouse") && command.name != "mouseMoved" else { return nil }
            pressed.fire()
            return .silence
        }
        let action = Task { try await harness.perform(.click(Fixture.point)) }
        try await within { await pressed.wait() }
        let release = Task { await harness.driver.releaseAll(seat: Fixture.seat) }
        for _ in 1...100 { #expect(harness.driver.offer(drag, context: context) != nil) }
        harness.browser.dropConnection(2)
        #expect(try await action.value.isUncertain)
        release.cancel()
    }
}
