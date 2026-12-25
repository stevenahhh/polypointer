import SeatCore
import Testing
@testable import CDPDriver

struct KeyTableTests {
    @Test func namesOfTheToolDescriptionAreKnown() throws {
        for (name, key) in [("Return", "Enter"), ("Tab", "Tab"), ("Escape", "Escape"), ("ArrowDown", "ArrowDown"), ("a", "a"), ("?", "?")] {
            #expect(try #require(KeyTable.stroke(for: KeyPress(key: name))).down["key"]?.string == key)
        }
        for name in ["한", "👍", "Hyper", "", "ab"] { #expect(KeyTable.stroke(for: KeyPress(key: name)) == nil, "\(name)") }
    }

    @Test func shortcutsEnterNoTextAndNeverTouchTheClipboard() throws {
        let all = try #require(KeyTable.stroke(for: KeyPress(key: "a", modifiers: [.command])))
        #expect(all.down["commands"] == ["selectAll"] && all.down["text"] == nil && !all.entersText)
        for key in ["c", "x", "v"] {
            #expect(try #require(KeyTable.stroke(for: KeyPress(key: key, modifiers: [.command]))).down["commands"] == nil)
        }
        let capital = try #require(KeyTable.stroke(for: KeyPress(key: "a", modifiers: [.shift])))
        #expect(capital.down["text"] == "A" && capital.down["code"] == "KeyA" && capital.down["modifiers"] == 8 && capital.entersText)
        let enter = try #require(KeyTable.stroke(for: KeyPress(key: "Return")))
        #expect(!enter.entersText)
    }
}
