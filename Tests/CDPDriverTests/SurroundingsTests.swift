import Foundation
import SeatCore
import Testing
@testable import CDPDriver

struct SurroundingsTests {
    @Test(arguments: [
        (["inItem": "yes", "texts": ["Order 12", "3 min ago", "2 days ago"]], .yes, Surroundings(["Order 12", "2 days ago"])),
        (["inItem": "no", "texts": []], .no, .none), (["inItem": "no", "texts": ["12:30:05"]], .no, .none),
        // An item needs a text that names it.
        (["inItem": "yes", "texts": []], .yes, .unknown), (["inItem": "yes", "texts": ["12:30:05"]], .yes, .unknown),
        (["inItem": "unknown", "texts": .null], .unknown, .unknown), (["inItem": "yes", "texts": .null], .yes, .unknown),
        (["inItem": "no", "texts": .null], .no, .unknown), (["inItem": "no", "texts": [1]], .no, .unknown),
        (["texts": []], .unknown, .unknown), (nil, .unknown, .unknown),
    ] as [(JSONValue?, ElementSignals.InItem, Surroundings)])
    func whatCannotBeReadIsUnknown(answer: JSONValue?, inItem: ElementSignals.InItem, surroundings: Surroundings) {
        let around = Around(answer)
        #expect(around.inItem == inItem && around.surroundings == surroundings)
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

    @Test func onlyWhileTypingAHintMayAppear() {
        let before = Around(["inItem": "no", "texts": ["Name"]])
        let hinted = Around(["inItem": "no", "texts": ["Name", "At least 2 letters"]])
        #expect(hinted.stillFits(before, isTyping: true) && !hinted.stillFits(before, isTyping: false))
        for isTyping in [true, false] {
            #expect(before.stillFits(before, isTyping: isTyping))
            #expect(!Around(["inItem": "yes", "texts": ["Name"]]).stillFits(before, isTyping: isTyping))
            let item = Around(["inItem": "yes", "texts": ["One"]])
            #expect(!Around(["inItem": "yes", "texts": ["Two"]]).stillFits(item, isTyping: isTyping))
            #expect(!Around(nil).stillFits(before, isTyping: isTyping) && Around(nil).stillFits(Around(nil), isTyping: isTyping))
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
}
