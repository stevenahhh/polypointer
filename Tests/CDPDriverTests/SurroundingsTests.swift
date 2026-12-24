import Foundation
import SeatCore
import Testing
@testable import CDPDriver

struct SurroundingsTests {
    private static let item: JSONValue = ["inItem": "yes", "texts": ["Order 12", "3 min ago"], "inDialogOrBar": "yes"]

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

    @Test func aDialogThatCouldNotBeReadIsUnknown() {
        #expect(Around(["inItem": "no", "texts": [], "inDialogOrBar": "yes"]).inDialogOrBar == .yes)
        #expect(Around(["inItem": "no", "texts": []]).inDialogOrBar == .unknown && Around(nil).inDialogOrBar == .unknown)
    }

    private static func judged(_ target: Target?, now: JSONValue) async throws -> Harness {
        let harness = try await Harness()
        let before = item
        harness.browser.onRead { name, _ in
            switch name {
            case "signals": .result(["token": "t", "role": "button", "around": before])
            case "aim": .result(FakeBrowser.aim("t"))
            case "focused": .result(["token": "t", "isClear": true, "hosts": 0])
            case "confirm": .result(["frame": "none", "moved": false, "around": now])
            case "around": .result(now)
            default: nil
            }
        }
        let signals = try await within { [driver = harness.driver] in await driver.signals(for: target, in: Fixture.window) }
        #expect(signals?.inItem == .yes && signals?.surroundings.texts == ["Order 12"])
        return harness
    }

    @Test func onlyWhileTypingAHintMayAppear() {
        let before = Around(["inItem": "no", "texts": ["Name"], "inDialogOrBar": "no"])
        let hinted = Around(["inItem": "no", "texts": ["Name", "At least 2 letters"], "inDialogOrBar": "no"])
        #expect(hinted.stillFits(before, isTyping: true) && !hinted.stillFits(before, isTyping: false))
        for isTyping in [true, false] {
            #expect(before.stillFits(before, isTyping: isTyping))
            #expect(!Around(["inItem": "yes", "texts": ["Name"], "inDialogOrBar": "no"]).stillFits(before, isTyping: isTyping))
            #expect(!Around(["inItem": "no", "texts": ["Name"], "inDialogOrBar": "yes"]).stillFits(before, isTyping: isTyping))
            let item = Around(["inItem": "yes", "texts": ["One"], "inDialogOrBar": "no"])
            #expect(!Around(["inItem": "yes", "texts": ["Two"], "inDialogOrBar": "no"]).stillFits(item, isTyping: isTyping))
            #expect(!Around(nil).stillFits(before, isTyping: isTyping) && Around(nil).stillFits(Around(nil), isTyping: isTyping))
        }
    }

    @Test(arguments: [
        (["inItem": "yes", "texts": ["Order 13", "3 min ago"], "inDialogOrBar": "yes"], true), (["inItem": "yes", "texts": ["Order 12"], "inDialogOrBar": "no"], true), (["inItem": "yes", "texts": .null], true), ([:], true),
        (["inItem": "yes", "texts": ["Order 12", "4 min ago"], "inDialogOrBar": "yes"], false),
    ] as [(JSONValue, Bool)])
    func nothingIsPressedOnceTheTextsChanged(now: JSONValue, isChanged: Bool) async throws {
        let click = try await Self.judged(Fixture.point, now: now)
        let clicked = try await click.perform(.click(Fixture.point))
        #expect(clicked.error == (isChanged ? .dispatchedUnverified(BrowserDriver.surroundingsChanged) : nil))
        #expect(click.browser.input == (isChanged ? ["mouseMoved"] : ["mouseMoved", "mousePressed", "mouseReleased"]))
        let key = try await Self.judged(nil, now: now)
        let pressed = try await key.perform(.pressKey(KeyPress(key: "Return")))
        #expect(pressed.error == (isChanged ? .notDispatched(.staleElement) : nil) && key.browser.input.isEmpty == isChanged)
    }
}
