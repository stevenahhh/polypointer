import Foundation
import SeatCore
import Synchronization
import Testing
@testable import CDPDriver

struct SurroundingsTests {
    @Test(arguments: [
        (["inItem": "yes", "texts": ["Order 12", "3 min ago", "2 days ago"]], .yes, Surroundings(["Order 12", "2 days ago"])),
        (["inItem": "no", "texts": []], .no, .none), (["inItem": "no", "texts": ["12:30:05"]], .no, .none),
        // An item can be named by the control alone, but not by a text that changes by itself.
        (["inItem": "yes", "texts": []], .yes, .none), (["inItem": "yes", "texts": ["12:30:05"]], .yes, .unknown),
        (["inItem": "unknown", "texts": .null], .unknown, .unknown), (["inItem": "yes", "texts": .null], .yes, .unknown),
        (["inItem": "no", "texts": .null], .no, .unknown), (["inItem": "no", "texts": [1]], .no, .unknown),
        (["texts": []], .unknown, .unknown), (nil, .unknown, .unknown),
    ] as [(JSONValue?, ElementSignals.InItem, Surroundings)])
    func whatCannotBeReadIsUnknown(answer: JSONValue?, inItem: ElementSignals.InItem, surroundings: Surroundings) {
        let around = Around(answer)
        #expect(around.inItem == inItem && around.surroundings.texts == surroundings.texts)
    }

    /// `now` is seen from the first look of the action on, or only from the last one, after the pointer moved.
    private static func judged(_ target: Target?, now: JSONValue, isLate: Bool = false) async throws -> Harness {
        let harness = try await Harness()
        let before: JSONValue = ["Order 12", "3 min ago"]
        harness.browser.onRead { name, _ in
            switch name {
            case "signals": .result(["token": "t", "role": "button", "inItem": "yes", "texts": before, "beside": 0])
            case "aim": .result(FakeBrowser.aim("t"))
            case "focused": .result(["token": "t", "hosts": 0])
            case "confirm", "confirmFocus":
                .result(["frame": "none", "same": true, "inItem": now["inItem"] ?? .null, "texts": now["texts"] ?? .null])
            case "around": .result(isLate ? ["inItem": "yes", "texts": before] : now)
            default: nil
            }
        }
        let signals = try await within { [driver = harness.driver] in await driver.signals(for: target, in: Fixture.window) }
        #expect(signals?.inItem == .yes && signals?.surroundings.texts == ["Order 12"])
        return harness
    }

    @Test func aHintMayAppearOnlyAfterTheFocus() {
        let before = Around(["inItem": "no", "texts": ["Name"]])
        let hinted = Around(["inItem": "no", "texts": ["Name", "At least 2 letters"]])
        #expect(hinted.stillFits(before, isAfterFocus: true) && !hinted.stillFits(before, isAfterFocus: false))
        for isAfterFocus in [true, false] {
            #expect(before.stillFits(before, isAfterFocus: isAfterFocus))
            #expect(!Around(["inItem": "yes", "texts": ["Name"]]).stillFits(before, isAfterFocus: isAfterFocus))
            let item = Around(["inItem": "yes", "texts": ["One"]])
            #expect(!Around(["inItem": "yes", "texts": ["Two"]]).stillFits(item, isAfterFocus: isAfterFocus))
            #expect(!Around(nil).stillFits(before, isAfterFocus: isAfterFocus) && Around(nil).stillFits(Around(nil), isAfterFocus: isAfterFocus))
        }
    }

    @Test(arguments: [
        (["inItem": "yes", "texts": ["Order 13", "3 min ago"]], true), (["inItem": "yes", "texts": .null], true), ([:], true),
        (["inItem": "yes", "texts": ["Order 12", "4 min ago"]], false),
    ] as [(JSONValue, Bool)])
    func nothingIsPressedOnceTheTextsChanged(now: JSONValue, isChanged: Bool) async throws {
        let click = try await Self.judged(Fixture.point, now: now, isLate: true)
        let clicked = try await click.perform(.click(Fixture.point))
        #expect(clicked.error == (isChanged ? .dispatchedUnverified(BrowserDriver.surroundingsChanged) : nil))
        #expect(click.browser.input == (isChanged ? ["mouseMoved"] : ["mouseMoved", "mousePressed", "mouseReleased"]))
        let key = try await Self.judged(nil, now: now)
        let pressed = try await key.perform(.pressKey(KeyPress(key: "Return")))
        #expect(pressed.error == (isChanged ? .notDispatched(.surroundingsChanged) : nil) && key.browser.input.isEmpty == isChanged)
    }

    /// The permit wants the texts compared before the first event, so not even the pointer moves or a field gets the focus.
    @Test func aChangeBeforeTheFirstEventSendsNothing() async throws {
        for intent in [
            Intent.click(Fixture.point), .typeText("x", into: Fixture.point),
            .drag(from: Fixture.point, to: Fixture.farPoint, kind: .html5), .drag(from: Fixture.farPoint, to: Fixture.point, kind: .html5),
        ] {
            let harness = try await Self.judged(Fixture.point, now: ["inItem": "yes", "texts": ["Order 13"]])
            #expect(try await harness.perform(intent).error == .notDispatched(.surroundingsChanged), "\(intent)")
            #expect(harness.browser.input.isEmpty && !harness.browser.commands.contains { $0.method == "DOM.focus" }, "\(intent)")
        }
    }

    /// While a person reads the prompt, only the engine compares, so what is not shown has to be in there too.
    @Test(arguments: [["states": "2"], ["rest": ["Berta"]]] as [[String: JSONValue]])
    func whatIsNotShownIsPartOfTheSurroundings(change: [String: JSONValue]) {
        let before: [String: JSONValue] = ["inItem": "no", "texts": ["Delete?"], "rest": ["Anna"], "states": "1"]
        let now = Around(.object(before.merging(change) { $1 })).surroundings
        #expect(now.texts == ["Delete?"] && now != Around(.object(before)).surroundings)
    }

    /// A text that finds no place in the prompt can still say which item it is.
    @Test func aTextThatIsLeftOutIsCompared() {
        func told(_ name: String) -> [Surroundings?] {
            let answer: JSONValue = ["inItem": "yes", "texts": ["4", "3", "2", .string(name), "1", ["label": "Memo", "value": "x", "secret": false]], "first": 4]
            return [Around(answer).surroundings, Around.withValues(answer)]
        }
        for (alice, bob) in zip(told("Alice"), told("Bob")) {
            #expect(alice?.texts == bob?.texts && alice?.texts?.contains("Alice") == false && alice != bob)
        }
    }

    @Test func aValueThatMayBeSecretIsNotShown() {
        let fields: JSONValue = ["texts": [
            "Pay", ["label": "Code", "words": "one-time-code", "value": "1234", "secret": false], ["label": "Memo", "value": "lunch", "secret": false],
            ["label": "To", "value": "Kim", "secret": false], ["label": "Amount of this transfer", "value": "50000", "secret": false],
        ], "unsaid": 1]
        let shown = Around.withValues(fields)
        // Neither the nearest text nor the amount is the one that finds no place.
        #expect(shown?.texts == ["Pay", "Amount of this \u{2026}: 50000", "Code"] && shown?.hiddenValues == [2] && shown?.leftOut == 3)
        #expect(Around.withValues(["texts": ["Pay"]]) == nil)
        let item = Around(["inItem": "yes", "texts": ["today", "open", "late", "Alice"], "first": 3]).surroundings
        #expect(item.texts == ["today", "open", "Alice"] && item.leftOut == 1)
    }

    private static let intents: [Intent] = [
        .click(Fixture.point), .hover(Fixture.point), .typeText("x", into: Fixture.point), .scroll(Fixture.point, dx: 0, dy: 9),
    ]

    /// A driver that says it compared, although it did not, would get past the permit. So a look answers for itself.
    @Test func withoutAComparisonThereIsNoEvent() async throws {
        for intent in Self.intents + [.drag(from: Fixture.point, to: Fixture.farPoint, kind: .html5)] {
            let harness = try await Harness()
            let refused = try await harness.perform(intent, textsMustBeUnchanged: true)
            #expect(refused.error == .notDispatched(.textsNotCompared), "\(intent), nobody rated it")
            #expect(!harness.browser.input.contains { $0 != "Input.setInterceptDrags" }, "\(intent)")
        }
        for intent in Self.intents {
            let harness = try await Harness(), driver = harness.driver
            _ = try await within { await driver.signals(for: Fixture.point, in: Fixture.window) }
            #expect(try await harness.perform(intent, textsMustBeUnchanged: true).error == nil, "\(intent)")
        }
    }

    /// The person's focus is checked while an event is authorized, and the page goes on meanwhile.
    @Test func aChangeWhileTheFirstEventIsAuthorizedSendsNothing() async throws {
        let key = Intent.pressKey(KeyPress(key: "Return")), save = Intent.pressKey(KeyPress(key: "s", modifiers: [.command]))
        for intent in Self.intents + [key, save] {
            let harness = try await Harness(), driver = harness.driver, isChanged = Mutex(false)
            let target = intent == key || intent == save ? nil : Fixture.point
            harness.browser.onRead { name, _ in
                let changed = isChanged.withLock { $0 }
                return switch name {
                case "focused" where intent == save: .result(["token": .null, "hosts": 0])
                case "unfocusedPage": .result("page")
                case "confirmFocus" where changed && intent == save: .result(["problem": "changed"])
                case "around" where changed, "confirmFocus" where changed:
                    .result(["same": true, "inItem": "no", "texts": ["Berta"]])
                default: nil
                }
            }
            _ = try await within { await driver.signals(for: target, in: Fixture.window) }
            let validity = FakeValidity { _ in
                isChanged.withLock { $0 = true }
                return nil
            }
            let result = try await harness.perform(intent, validity: validity, textsMustBeUnchanged: true)
            #expect(result.error == .notDispatched(.surroundingsChanged) && validity.events == 1, "\(intent): \(result.text)")
            #expect(harness.browser.input.isEmpty, "\(intent)")
        }
    }

    /// They were unknown for the rating and still are. That is no comparison.
    @Test func unknownTextsAreNotCompared() async throws {
        for hidden in [["texts": .null, "beside": 0], ["texts": ["One"], "beside": 1001]] as [[String: JSONValue]] {
            let harness = try await Harness(), driver = harness.driver
            let near: [String: JSONValue] = ["inItem": "no", "texts": hidden["texts"]!, "frame": "none", "same": true]
            harness.browser.onRead { name, _ in
                switch name {
                case "signals": .result(.object(near.merging(["token": "t", "role": "button", "beside": hidden["beside"]!]) { $1 }))
                case "aim": .result(FakeBrowser.aim("t"))
                case "around", "confirm": .result(.object(near))
                default: nil
                }
            }
            let signals = try await within { await driver.signals(for: Fixture.point, in: Fixture.window) }
            #expect(signals?.surroundings == .unknown)
            #expect(try await harness.perform(.click(Fixture.point), textsMustBeUnchanged: true).error == .notDispatched(.textsNotCompared))
            #expect(harness.browser.input.isEmpty)
        }
    }

    /// Command-S goes to the page when nothing has the focus, and then the page has to stay as it is.
    @Test(arguments: [("page", nil, nil), (.null, nil, .textsNotCompared), ("page", "changed", .surroundingsChanged)]
        as [(JSONValue, JSONValue?, NotDispatchedReason?)])
    func aCommandWithNothingFocusedComparesThePage(bare: JSONValue, problem: JSONValue?, reason: NotDispatchedReason?) async throws {
        let harness = try await Harness()
        harness.browser.onRead { name, _ in
            switch name {
            case "focused": .result(["token": .null, "hosts": 0])
            case "unfocusedPage": .result(bare)
            case "confirmFocus": .result(problem.map { ["problem": $0] } ?? ["same": true])
            default: nil
            }
        }
        let saved = try await harness.perform(.pressKey(KeyPress(key: "s", modifiers: [.command])), textsMustBeUnchanged: true)
        #expect(saved.error == reason.map { .notDispatched($0) })
        #expect(harness.browser.input.isEmpty == (reason != nil))
    }
}
