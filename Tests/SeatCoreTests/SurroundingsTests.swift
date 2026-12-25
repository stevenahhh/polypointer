import Foundation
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

    /// At every place where the cut can fall. Chinese, Japanese and many Korean texts have no spaces.
    @Test(arguments: ["1,250,000원", "1250000", "USD 1,250.50", "- 1,250,000 won", "5 hundred thousand won", "1억 5000만원", "¥1,250,000", "1 250 000 €", "110-234-567890",
                      "1.5 bn", "5 M", "10 k", "minus 1,250,000", "마이너스 1,250,000", "(1,250,000)", "(1,250.50 USD)"])
    func aLongTextEndsWithNoPartOfANumber(number: String) throws {
        for filler in ["가", "字", "word "] {
            for length in 150...210 {
                let start = String(repeating: "x", count: length % filler.count) + String(repeating: filler, count: length / filler.count)
                let told = try #require(Surroundings([start + number + "을보냅니다 and more" + start]).texts?.first)
                #expect(told.unicodeScalars.count <= Surroundings.maxLength && told.hasSuffix("\u{2026}"))
                #expect(told.contains(number) || !told.contains { $0.isNumber || "$€¥-".contains($0) }, "\(length): \(told.suffix(40))")
                #expect(told.contains(number) || !told.contains("USD") && !told.contains("hundred") && !told.contains("won") && !told.contains("minus") && !told.contains("마이너스"), "\(length): \(told.suffix(40))")
            }
        }
    }

    @Test func aTextThatIsNotCutHasNoEllipsis() {
        let text = String(repeating: "가", count: Surroundings.maxLength)
        #expect(Surroundings([text]).texts == [text])
        #expect(Surroundings([text + "나"]).texts != [text])
    }

    @Test(arguments: ["\u{200B}", "\u{2060}\u{FEFF}", "\u{3164}", "\u{2800}", "\u{202E}", "\u{0}", "\u{E000}", "\u{200B} \u{AD}", "\u{301}", "\u{20DD}\u{FE0F}", "\u{302} \u{303}"])
    func invisibleTextTakesNoPlace(invisible: String) {
        #expect(Surroundings([invisible, invisible, invisible, "Bob"]).texts == ["Bob"])
        #expect(Surroundings([invisible]) == .none)
        #expect(Surroundings([String(repeating: invisible, count: 300) + "Bob"]).texts == ["Bob"])
        #expect(Surroundings(["Bob" + String(repeating: " ", count: 300) + "Smith"]).texts == ["Bob Smith"])
        #expect(Surroundings(["e\u{301}"]).texts == ["\u{E9}"])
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
        let hidden = Surroundings(["Name", "\u{200B}", "PIN"], hiddenValues: [1, 2], leftOut: 2)
        #expect(hidden.texts == ["Name", "PIN"] && hidden.hiddenValues == [1] && hidden.leftOut == 3)
        let both = Surroundings(["Send"]).joined(with: hidden).including(["x"])
        #expect(both.texts == ["Send", "Name", "PIN"] && both.hiddenValues == [2] && both.leftOut == 3)
        #expect(Surroundings(["a", "b"]).joined(with: hidden).leftOut == 4)
        // The person was told that a value is hidden, and how many are left out says nothing about the target.
        #expect(!Surroundings(["PIN"]).stillShows(Surroundings(["PIN"], hiddenValues: [0])))
        #expect(Surroundings(["PIN"], leftOut: 1).stillShows(Surroundings(["PIN"])))
        #expect(Surroundings.unknown.joined(with: to) == .unknown)
    }

    @Test func eachOfThreeControlsShowsItsNearestText() {
        let all = [Surroundings(["Alice", "Team", "x"]), Surroundings(["Bob", "y"]), Surroundings(["Carol"])]
        #expect(Surroundings.joined(all).texts == ["Alice", "Bob", "Carol"])
        #expect(Surroundings.joined(all) != .joined([all[0], Surroundings(["Bob", "z"]), all[2]]))
        #expect(Surroundings.joined(all + [.unknown]) == .unknown)
    }

    @Test(arguments: [
        "방금", "방금 전", "3분 전", "약 2시간 전", "45초 남음", " 5 min ago ", "2 minutes ago", "an hour ago", "Just now", "30 seconds left",
        "12:04:33", "오후 3:04:05", "1:02:03 PM", "3분 전".decomposedStringWithCanonicalMapping, "3\u{200B}분 전",
    ])
    func timeThatGoesOnIsRecognised(text: String) {
        #expect(Surroundings.changesByItself(text))
    }

    @Test(arguments: [
        "", "Alice", "10:30", "오후 3:30", "2 days ago", "3일 전", "12월 30일", "+2.1%", "45%", "50,000원", "Order #4821", "3분 카레",
        "Alice, 2 min ago", "Deleted 2 min ago", "minutes ago",
    ])
    func textThatCanTellItemsApartStays(text: String) {
        #expect(!Surroundings.changesByItself(text))
    }

    @Test func aTextThatIsNotShownCountsToo() {
        let shown = Surroundings(["Draft"])
        #expect(shown.including(["Alice"]).texts == ["Draft"])
        #expect(shown.including(["Alice"]) == shown.including(["Alice"]))
        #expect(shown.including(["Alice"]) != shown.including(["Bob"]))
        #expect(Surroundings.none.including(["Alice"]) != Surroundings.none.including(["Bob"]))
        #expect(Surroundings.unknown.including(["Alice"]) == .unknown)
    }

    @Test func keptTextsMayGetCompanyButMayNotGo() {
        func page(_ texts: String...) -> Surroundings { Surroundings(["Draft"]).including([], keeping: texts) }
        let approved = page("Alice", "Alice", "Hello")
        #expect(page("New", "Hello", "Alice", "Alice").stillShows(approved))
        for gone in [page("Alice", "Hello"), page("Alice", "Alice", "Hello!"), page(), .unknown] { #expect(!gone.stillShows(approved)) }
        #expect(!Surroundings(["Other"]).including([], keeping: ["Alice", "Alice", "Hello"]).stillShows(approved))
        #expect(!Surroundings(["Draft"]).including(["Title"], keeping: ["Alice", "Alice", "Hello"]).stillShows(approved))
        // Of an action with two ends, those of both.
        let other = Surroundings(["End"])
        #expect(page("Alice", "New").joined(with: other).stillShows(page("Alice").joined(with: other)))
        #expect(!page("New").joined(with: other).stillShows(page("Alice").joined(with: other)))
    }

    @Test func textsAreNotInDescriptions() {
        let surroundings = Surroundings(["Alice"])
        var dumped = ""
        dump(surroundings, to: &dumped)
        for text in ["\(surroundings)", String(reflecting: surroundings), dumped] { #expect(!text.contains("Alice")) }
    }
}
