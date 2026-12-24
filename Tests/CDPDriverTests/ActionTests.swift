import CoreGraphics
import Foundation
@_spi(PermitMint) import SeatCore
import Synchronization
import Testing
@testable import CDPDriver

struct ActionTests {
    @Test func everyKindOfActionIsVerifiedByThePage() async throws {
        let harness = try await Harness()
        let card = try #require(try await harness.observe().elements.first)
        #expect(card.label == "card")
        // The page starts 100 points below the top of its window.
        #expect(card.frame == CGRect(x: 10, y: 120, width: 100, height: 30))
        let intents: [Intent] = [
            .click(.element(card.ref)), .hover(Fixture.point), .typeText("한글", into: .element(card.ref)),
            .pressKey(KeyPress(key: "Return")), .scroll(Fixture.point, dx: 0, dy: 30), drag,
        ]
        for intent in intents { #expect(try await harness.perform(intent).isVerified, "\(intent)") }
    }

    @Test func aPointIsSentInPageCoordinates() async throws {
        let harness = try await Harness()
        #expect(try await harness.perform(.click(Fixture.point)).isVerified)
        let press = try #require(harness.browser.commands.first { $0.name == "mousePressed" })
        #expect(press.params["x"] == 60 && press.params["y"] == 30)
        // The toolbar of the browser is not part of the page.
        #expect(try await harness.perform(.click(.point(WindowPoint(x: 60, y: 40)))).error == .notDispatched(.unsupported))
    }

    @Test func everyEventIsAuthorizedFirst() async throws {
        let counts: [(Intent, Int)] = [(.click(Fixture.point), 3), (.pressKey(KeyPress(key: "a")), 2), (drag, 8)]
        for (intent, count) in counts {
            let harness = try await Harness()
            let validity = FakeValidity()
            #expect(try await harness.perform(intent, validity: validity).isVerified)
            #expect(validity.events == count, "\(intent)")
        }
    }

    @Test func proofComesOnlyFromThePage() async throws {
        let reports: [(JSONValue, String)] = [
            (["by": .null, "arrived": true, "elsewhere": false, "condition": "fails"], "does not hold"),
            (["by": .null, "arrived": true, "elsewhere": false, "condition": "holds"], "held already before"),
            (["by": .null, "arrived": false, "elsewhere": true, "condition": .null], "another element"),
            (["by": .null, "arrived": false, "elsewhere": false, "condition": .null], "reported no"),
            (["by": "gone", "arrived": true, "elsewhere": false, "condition": "gone"], "is gone"),
            (["by": .null, "arrived": true, "elsewhere": false, "condition": "secure"], "secure field"),
        ]
        for (report, words) in reports {
            let harness = try await Harness()
            harness.browser.onRead { name, _ in name == "proof" || name == "untilProof" ? .result(report) : nil }
            let expect = Condition(.textPresent, text: "비밀 문구")
            for intent in [Intent.click(Fixture.point, expect: expect), .drag(from: Fixture.point, to: Fixture.farPoint, kind: .html5, expect: expect)] {
                let result = try await harness.perform(intent)
                #expect(result.isUnverified && result.text.contains(words), "\(result.text)")
                #expect(!result.text.contains("비밀"))
            }
        }
    }

    @Test func aPageThatNeverProvesAnythingIsAskedOnceMoreAndIsUncertain() async throws {
        let harness = try await Harness()
        harness.browser.onRead { name, _ in
            switch name {
            case "proof": .result(["by": .null, "arrived": true, "elsewhere": false, "condition": .null])
            case "untilProof": .silence
            default: nil
            }
        }
        // Only the wait for a proof ends within a second; every command has longer.
        let action = Task { try await harness.perform(.click(Fixture.point)) }
        try await within { [clock = harness.clock] in await clock.waitForSleeper(dueWithin: .seconds(1)) }
        harness.clock.advance(by: .seconds(1))
        #expect(try await action.value.isUnverified)
        let reads = harness.browser.commands.compactMap { $0.params["arguments"]?.array?.first?["value"]?.string }
        #expect(reads.suffix(4) == ["proof", "untilProof", "cancel", "proof"])
    }

    @Test func aNavigationProvesOnlyWhatWasExpected() async throws {
        let expect = Condition(.textPresent, text: "x")
        for (before, condition, after, isProven) in [
            ("fails", expect, "holds", true), ("holds", expect, "holds", false), ("fails", expect, "gone", false), ("fails", nil, "holds", false),
        ] as [(String, Condition?, String, Bool)] {
            for intent in [Intent.click(Fixture.point, expect: condition), .drag(from: Fixture.point, to: Fixture.farPoint, kind: .html5, expect: condition)] {
                let harness = try await Harness()
                harness.browser.onRead { name, _ in
                    switch name {
                    case "confirm": .result(["frame": "none", "moved": false, "also": [], "condition": .string(before)])
                    case "proof": .result(["by": .null, "arrived": true, "elsewhere": false, "condition": "fails"])
                    case "untilProof": .error(-32000, "Inspected target navigated or closed")
                    case "untilHolds": .result(.string(after))
                    default: nil
                    }
                }
                let result = try await harness.perform(intent)
                #expect(result.isVerified == isProven && result.isUncertain == !isProven, "\(result.text)")
            }
        }
    }

    @Test func anElementOfThePageBeforeProvesNothingInTheNext() async throws {
        let harness = try await Harness()
        let ref = try #require(try await harness.observe().elements.first?.ref)
        harness.browser.onRead { name, _ in name == "proof" ? .error(-32000, "Inspected target navigated or closed") : nil }
        let within = Condition(.textPresent, text: "x", within: ref)
        #expect(try await harness.perform(.click(Fixture.point, expect: within)).isUnverified)
    }

    @Test func aCommandWithoutAnAnswerMayHaveWorked() async throws {
        for reaction in [FakeBrowser.Reaction.silence, .drop, .error(-32000, "Internal error")] {
            let harness = try await Harness()
            harness.browser.on { $0.name == "mousePressed" ? reaction : nil }
            let result = try await harness.letTimePass(after: { $0.name == "mousePressed" }) {
                try await harness.perform(.click(Fixture.point))
            }
            guard case .dispatchedUnverified = result.error else {
                Issue.record("\(reaction): \(result.text)")
                continue
            }
        }
    }

    @Test func aRefusalBeforeTheFirstEventSendsNothing() async throws {
        let harness = try await Harness()
        for problem in ["stale", "other"] {
            harness.browser.onRead { name, _ in name == "aim" ? .result(["problem": .string(problem), "others": [["token": "t"]]]) : nil }
            let expected = ActionError.notDispatched(.staleElement)
            for intent in [Intent.click(Fixture.point), .typeText("x", into: Fixture.point), .scroll(Fixture.point, dx: 0, dy: 9), drag] {
                #expect(try await harness.perform(intent).error == expected)
            }
        }
        #expect(harness.browser.input.isEmpty)
    }

    @Test func aTargetThatChangesUnderThePointerIsNotPressed() async throws {
        let harness = try await Harness()
        harness.browser.onRead { name, _ in name == "confirm" ? .result(["problem": "stale"]) : nil }
        #expect(try await harness.perform(.click(Fixture.point)).isUncertain)
        #expect(harness.browser.input == ["mouseMoved"])
    }

    /// The browser sees what the reader cannot: closed shadow roots, and frames.
    @Test func aPointTheBrowserSeesDifferentlyIsRefused() async throws {
        for answer in [FakeBrowser.Reaction.result(["backendNodeId": 8]), .error(-32000, "No node found at given location")] {
            let harness = try await Harness()
            harness.browser.on { $0.method == "DOM.getNodeForLocation" ? answer : nil }
            for intent in [Intent.click(Fixture.point), .hover(Fixture.point), drag] {
                #expect(try await harness.perform(intent).error == .notDispatched(.staleElement))
            }
            #expect(await harness.driver.signals(for: Fixture.point, in: Fixture.window) == nil)
            #expect(harness.browser.input.isEmpty)
        }
    }

    /// Something can wait in a closed shadow root around the target, and only the browser knows of the root.
    @Test(arguments: [0, 1])
    func aClosedRootOnTheWayMakesTheTargetUnknown(seenAfter: Int) async throws {
        for (target, intent) in [(Fixture.point, Intent.click(Fixture.point)), (nil, .pressKey(KeyPress(key: "Return")))] {
            let harness = try await Harness(), asked = Mutex(0)
            harness.browser.on { command in
                guard command.method == "DOM.describeNode", command.params["objectId"] == "host",
                      asked.withLock({ $0 += 1; return $0 }) > seenAfter
                else { return nil }
                return .result(["node": ["backendNodeId": 7, "shadowRoots": [["shadowRootType": "closed"]]]])
            }
            let result = try await harness.perform(intent)
            #expect(target != nil && seenAfter == 1 ? result.isUncertain : result.error == .notDispatched(.staleElement), "\(result.text)")
            #expect(harness.browser.input == (target != nil && seenAfter == 1 ? ["mouseMoved"] : []))
            #expect(await harness.driver.signals(for: target, in: Fixture.window) == nil)
        }
    }

    @Test func whatThePointerRevealsIsNotPressed() async throws {
        for (name, arguments) in [("other", ["problem": "other", "others": [["token": "t-9"]]]), ("frame", ["frame": "crossOrigin", "moved": true, "also": []])]
            as [(String, JSONValue)] {
            let harness = try await Harness()
            harness.browser.onRead { read, _ in read == "confirm" ? .result(arguments) : nil }
            let result = try await harness.perform(.click(Fixture.point))
            #expect(result.isUncertain && result.text.contains("t-9") == (name == "other"))
            #expect(harness.browser.input == ["mouseMoved"])
        }
    }

    @Test func aTargetThatWasDrawnAnewIsAskedAboutAgain() async throws {
        let harness = try await Harness()
        let looks = Mutex(0)
        harness.browser.onRead { name, _ in
            guard name == "confirm" else { return nil }
            return .result(["frame": "none", "also": [], "moved": .bool(looks.withLock { $0 += 1; return $0 } < 3)])
        }
        #expect(try await harness.perform(.click(Fixture.point)).isVerified)
        looks.withLock { $0 = -9 }
        #expect(try await harness.perform(.click(Fixture.point)).isUncertain, "it never rests")
    }

    @Test func aScriptInsideTheTargetMakesAnotherControl() async throws {
        let harness = try await Harness()
        harness.browser.onRead { name, _ in
            switch name {
            case "aim": .result(FakeBrowser.aim("box", inner: 1))
            case "innerRecord": .result(["token": "inner", "role": "text", "secure": false, "x": 0, "y": 0, "width": 9, "height": 9])
            default: nil
            }
        }
        #expect(try await harness.perform(.click(Fixture.point)).isVerified)
        harness.browser.on { $0.method == "DOMDebugger.getEventListeners" ? .result(["listeners": [["type": "click"]]]) : nil }
        #expect(try await harness.perform(.click(Fixture.point)).error == .notDispatched(.staleElement))
        #expect(await harness.driver.obstacles(to: Fixture.point, in: Fixture.window).map(\.ref) == [ElementRef(token: "inner")])
    }

    @Test func anOffscreenElementIsScrolledIntoViewWithAuthority() async throws {
        let harness = try await Harness()
        let ref = try #require(try await harness.observe().elements.first?.ref)
        let asked = Mutex(0)
        harness.browser.onRead { name, _ in
            guard name == "aim", asked.withLock({ $0 += 1; return $0 }) == 1 else { return nil }
            return .result(["problem": "offscreen"])
        }
        let validity = FakeValidity()
        #expect(try await harness.perform(.click(.element(ref)), validity: validity).isVerified)
        #expect(harness.browser.input.first == "DOM.scrollIntoViewIfNeeded" && validity.events == 4)
    }

    @Test func secureFieldsGetNoText() async throws {
        let harness = try await Harness()
        harness.browser.onRead { name, _ in
            switch name {
            case "prepareText", "focusProblem": .result(["problem": "secure"])
            default: nil
            }
        }
        #expect(try await harness.perform(.typeText("x", into: nil)).error == .notDispatched(.unsupported))
        #expect(try await harness.perform(.pressKey(KeyPress(key: "x"))).error == .notDispatched(.unsupported))
        #expect(harness.browser.input.isEmpty)
    }

    @Test func framesNeedTheirOwnVerdict() async throws {
        for (frame, verdicts) in [
            ("sameSite", BrowserVerdicts(coveredDrag: .go, crossOriginFrame: .go)),
            ("crossOrigin", BrowserVerdicts(coveredDrag: .go, sameSiteFrame: .go)),
        ] {
            for (given, isAllowed) in [(verdicts, false), (Fixture.allGo, true)] {
                let harness = try await Harness(verdicts: given)
                harness.browser.onRead { name, arguments in
                    guard name == "aim", arguments.array?[1] == "drop" else { return nil }
                    return .result(FakeBrowser.aim("t", frame: frame))
                }
                let result = try await harness.perform(drag)
                #expect(result.isVerified == isAllowed)
                if !isAllowed { #expect(result.error == .notDispatched(.unsupported) && harness.browser.input.isEmpty) }
            }
        }
    }

    @Test func aPageCannotNameFilesInItsDrop() async throws {
        let harness = try await Harness()
        harness.browser.setDragData(["items": [], "files": ["/etc/passwd"], "dragOperationsMask": 1])
        #expect(try await harness.perform(drag).isVerified)
        let drop = try #require(harness.browser.commands.first { $0.name == "drop" })
        #expect(drop.params["data"] == ["items": [], "dragOperationsMask": 1])
    }

    @Test func receiptsNeverHoldTypedText() async throws {
        let harness = try await Harness()
        harness.browser.on { $0.method == "Input.insertText" ? .error(-32000, "secret words") : nil }
        #expect(try await !harness.perform(.typeText("secret words", into: nil)).text.contains("secret"))
    }
}
