import SeatCore
import Testing

@Suite struct SurroundingsTests {
    @Test func keepsTheThreeNearestTextsAndCutsLongOnes() {
        let long = String(repeating: "e\u{301}", count: 500)
        let texts = Surroundings(["Alice", " \n", long, "Team", "fourth"]).texts
        #expect(texts?.count == Surroundings.maxTexts)
        #expect(texts?.first == "Alice")
        #expect(texts?[1].unicodeScalars.count == Surroundings.maxLength)
        #expect(texts?.last == "Team")
    }

    @Test(arguments: ["\u{200B}", "\u{2060}\u{FEFF}", "\u{3164}", "\u{2800}", "\u{202E}", "\u{0}", "\u{E000}", "\u{200B} \u{AD}"])
    func invisibleTextTakesNoPlace(invisible: String) {
        #expect(Surroundings([invisible, invisible, invisible, "Bob"]).texts == ["Bob"])
        #expect(Surroundings([invisible]) == .none)
        #expect(Surroundings([String(repeating: invisible, count: 300) + "Bob"]).texts == ["Bob"])
        #expect(Surroundings(["Bob" + String(repeating: " ", count: 300) + "Smith"]).texts == ["Bob Smith"])
    }

    @Test func noTextsAreNotTheSameAsUnknownOnes() {
        #expect(Surroundings.none.texts == [])
        #expect(Surroundings.unknown.texts == nil)
        #expect(Surroundings.none != .unknown)
        #expect(Surroundings([" "]) == .none)
    }

    @Test(arguments: [
        (["Alice"], ["Bob"]), (["Alice", "Team"], ["Team", "Alice"]), (["Alice"], []), (["a", "b", "c", "d"], ["a", "b", "c", "e"]),
        ([String(repeating: "x", count: 300) + "Alice"], [String(repeating: "x", count: 300) + "Bob"]),
    ])
    func everyChangeIsNoticed(before: [String], after: [String]) {
        #expect(Surroundings(before) != Surroundings(after))
        #expect(Surroundings(before) == Surroundings(before))
        #expect(Surroundings(["x"]).joined(with: Surroundings(before)) != Surroundings(["x"]).joined(with: Surroundings(after)))
    }

    @Test func bothEndsOfADragTakeTurns() {
        let from = Surroundings(["Alice", "Team"]), to = Surroundings(["Trash"])
        #expect(from.joined(with: to).texts == ["Alice", "Trash", "Team"])
        #expect(from.joined(with: .unknown) == .unknown)
        #expect(Surroundings.unknown.joined(with: to) == .unknown)
    }

    @Test func textsAreNotInDescriptions() {
        let surroundings = Surroundings(["Alice"])
        var dumped = ""
        dump(surroundings, to: &dumped)
        for text in ["\(surroundings)", String(reflecting: surroundings), dumped] { #expect(!text.contains("Alice")) }
    }
}
