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
            case "confirm": .result(["frame": "none", "moved": false, "also": [], "around": now])
            case "around": .result(now)
            default: nil
            }
        }
        let signals = try await within { [driver = harness.driver] in await driver.signals(for: target, in: Fixture.window) }
        #expect(signals?.inItem == .yes && signals?.surroundings.texts == ["Order 12"])
        return harness
    }

    /// A button in a link: one press, two controls. The question named both.
    @Test(arguments: [
        (["link"], ["Order 12"], true), ([], ["Order 12"], false), (["other"], ["Order 12"], false),
        (["link", "more"], ["Order 12"], false), (["link"], ["Order 13"], false),
    ] as [([String], [String], Bool)])
    func allThatActTogetherAreComparedAgain(also: [String], texts: [String], isPressed: Bool) async throws {
        let harness = try await Harness()
        let around: JSONValue = ["inItem": "yes", "texts": ["Order 12"], "inDialogOrBar": "no"]
        let later: JSONValue = ["inItem": "yes", "texts": .array(texts.map { .string($0) }), "inDialogOrBar": "no"]
        harness.browser.onRead { name, arguments in
            switch name {
            case "aim" where arguments.array?[1] == "type": .result(["problem": "other", "others": [["token": "t"], ["token": "link"]]])
            case "aim": .result(FakeBrowser.aim("t", also: ["link"]))
            case "signals": .result(["token": arguments.array?[0] ?? .null, "role": "button", "label": "x", "around": around])
            case "confirm":
                .result(["frame": "none", "moved": false, "around": around, "also": .array(also.map { .string($0) }), "alsoAround": .array(also.map { _ in later })])
            default: nil
            }
        }
        #expect(try await harness.perform(.click(Fixture.point)).error == .notDispatched(.staleElement), "nobody was told of the link")
        #expect(harness.browser.input.isEmpty)
        func signals() async throws -> ElementSignals? {
            try await within { [driver = harness.driver] in await driver.signals(for: Fixture.point, in: Fixture.window) }
        }
        #expect(try await signals()?.alsoActs.map(\.identity) == ["link"])
        #expect(try await harness.perform(.click(Fixture.point)).isVerified == isPressed)
        #expect(harness.browser.input == (isPressed ? ["mouseMoved", "mousePressed", "mouseReleased"] : ["mouseMoved"]))
        _ = try await signals()
        #expect(try await harness.perform(.typeText("x", into: Fixture.point)).error == .notDispatched(.staleElement))
    }

    @Test func outsideOfAnItemAHintMayAppear() {
        let before = Around(["inItem": "no", "texts": ["Name"], "inDialogOrBar": "no"])
        #expect(Around(["inItem": "no", "texts": ["Name", "At least 2 letters"], "inDialogOrBar": "no"]).stillFits(before))
        #expect(!Around(["inItem": "yes", "texts": ["Name"], "inDialogOrBar": "no"]).stillFits(before))
        #expect(!Around(["inItem": "no", "texts": ["Name"], "inDialogOrBar": "yes"]).stillFits(before))
        #expect(!Around(nil).stillFits(before) && Around(nil).stillFits(Around(nil)))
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
