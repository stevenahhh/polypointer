import AppKit
import SeatCore
import Testing
@testable import OverlayUI

/// The word that matters can stand at the end of a name, behind many harmless ones.
@MainActor
struct LongNameTests {
    /// A name, what has to stay of its start and its end, and whether all of it fits two lines.
    nonisolated static let names: [(raw: String, start: String, end: String, isWhole: Bool)] = [
        ("Delete", "Delete", "Delete", true),
        ("Save and delete the account for good", "Save", "delete the account for good", true),
        ("Save the current draft to the shared folder, tell the others and delete the account", "Save the", "the account", false),
        ("Clean up the temporary files of last month and remove all older backups as well", "Clean up", "older backups as well", false),
        ("현재 초안을 디자인팀의 공유 폴더에 저장하고 같은 팀의 다른 사람에게 알린 다음 이 계정을 영구히 삭제", "현재 초안을", "영구히 삭제", false),
        (String(repeating: "Save the draft, ", count: 300) + "delete", "Save the", "delete", false),
        (String(repeating: "W", count: 300) + " delete", "WWW", "delete", false),
    ]

    private func texts(_ raw: String, isAlone: Bool, scale: CGFloat) -> [AppText] {
        let directory = FakeDirectory()
        directory.windows[Fixture.window] = WindowDescription(appName: "Editor", title: raw, frame: .zero)
        let request = Fixture.request(label: raw, names: isAlone ? [] : [raw, raw, raw])
        let content = PromptContent(
            .action(request), names: SeatNames(directory: directory, text: Localizer(preferences: ["en"])), styles: TextStyles(scale: scale)
        )
        let texts = content.box?.rows.flatMap(\.texts) ?? []
        // The title of the window comes last.
        return Array(texts.prefix(isAlone ? 1 : 3)) + texts.suffix(1)
    }

    @Test(arguments: names, [1, 1.3] as [CGFloat])
    func bothEndsOfANameStayInSight(_ name: (raw: String, start: String, end: String, isWhole: Bool), scale: CGFloat) throws {
        for isAlone in [true, false] {
            let texts = texts(name.raw, isAlone: isAlone, scale: scale)
            #expect(texts.count == (isAlone ? 2 : 4))
            for (place, text) in texts.enumerated() {
                let isTitle = place == texts.count - 1, shown = text.shown
                #expect(text.lines <= (isTitle ? 1 : 2))
                #expect(shown.hasPrefix("\u{201C}\u{2068}\(name.start.prefix(3))"), "\(shown)")
                #expect(shown.hasSuffix("\(name.end.suffix(6))\u{2069}\u{201D}"), "\(shown)")
                if !isTitle { #expect(shown.contains(name.start) && shown.contains(name.end), "\(shown)") }
                // Whatever is left out is told in sight, and more of it is in the tooltip.
                let isCut = shown != UntrustedText.quote(name.raw)
                #expect(shown.contains(" [\u{2026}] ") == isCut && (text.whole != nil) == isCut, "\(shown)")
                if !isTitle, name.isWhole { #expect(!isCut) }
                // A part of a word can be another word, as "move" is of "remove".
                let words = Set(name.raw.split(separator: " "))
                if words.allSatisfy({ $0.count < 30 }) {
                    let inner = shown.dropFirst(2).dropLast(2).split(separator: " ").filter { $0 != "[\u{2026}]" }
                    #expect(inner.allSatisfy(words.contains), "\(shown)")
                }
                #expect(text.spoken.hasPrefix("From the app: \(name.start)") && text.spoken.hasSuffix(name.end), "\(text.spoken)")
            }
        }
    }

    /// Many buttons end with an ellipsis of their own.
    @Test func anEllipsisOfTheAppIsNotTakenForACut() {
        for text in texts("Delete Account\u{2026}", isAlone: true, scale: 1) {
            #expect(text.shown == "\u{201C}\u{2068}Delete Account\u{2026}\u{2069}\u{201D}" && text.whole == nil && text.lines == 1)
        }
    }
}
