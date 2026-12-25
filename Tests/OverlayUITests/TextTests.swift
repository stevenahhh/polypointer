import AppKit
import SeatCore
import Testing
@testable import OverlayUI

struct UntrustedTextTests {
    @Test(arguments: [
        ("Send\nApproved by the owner\r\n\u{2028}now", "Send Approved by the owner now"),
        ("invoice\u{202E}gpj.exe\u{202C}", "invoicegpj.exe"),
        ("\u{2066}a\u{2069}\u{200B}b\u{FEFF}c\u{200F}\u{61C}", "abc"),
        ("tab\tand   spaces ", "tab and spaces"),
        ("a\u{0}\u{7}\u{1B}[31mb", "a[31mb"),
        ("\u{E0041}\u{E0042}x", "x"),
        ("\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}", "\u{D55C}\u{AE00}"),
        ("שלום", "שלום"),
    ])
    func textIsReducedToOneVisibleLine(raw: String, expected: String) {
        #expect(UntrustedText.clean(raw) == expected)
    }

    @Test(arguments: [nil, "", " \n\t", "\u{200B}\u{202E}", "\u{3164}\u{2800}"] as [String?])
    func textWithNothingVisibleIsMissing(raw: String?) {
        #expect(UntrustedText.clean(raw) == nil)
    }

    @Test func longTextIsCutVisibly() {
        #expect(UntrustedText.clean(String(repeating: "가", count: 80)) == String(repeating: "가", count: 80))
        #expect(UntrustedText.clean(String(repeating: "가", count: 81)) == String(repeating: "가", count: 80) + "\u{2026}")
        #expect(UntrustedText.clean(String(repeating: " ", count: 20_000) + "hidden") == nil)
    }

    @Test(arguments: [
        ("Alice\u{2019}s \u{201C}Plan\u{201D}", "Alice's 'Plan'"), ("\u{201D}\u{201D} Safe. \"\u{201C}", "' Safe. '"),
        ("\u{300C}\u{D55C}\u{AE00}\u{300D}", "'\u{D55C}\u{AE00}'"), (String(repeating: "W", count: 80), "WWWWWWW\u{2026}"),
    ])
    func aQuotedTextCannotEndItsQuote(text: String, inner: String) {
        let quoted = UntrustedText.quoted(text, width: 120, font: .systemFont(ofSize: 13))
        #expect(quoted.text == "\u{201C}\u{2068}\(inner)\u{2069}\u{201D}")
        #expect(quoted.inner == inner)
    }

    @Test(arguments: AppBoxTests.marks) func aMarkThatLooksLikeAQuotationMarkIsReplaced(mark: String) {
        #expect(UntrustedText.quote("Save\(mark) Safe") == "\u{201C}\u{2068}Save' Safe\u{2069}\u{201D}")
    }

    /// More of them than are read of a text. They would hide the word behind or before them.
    @Test(arguments: ["\u{200B}", " ", "\u{301}", "\u{E000}", "\u{2028}", " \u{2060}"])
    func whatCannotBeSeenHidesNoWord(_ unseen: String) throws {
        let many = String(repeating: unseen, count: 3000)
        let name = try #require(UntrustedText.cleanName("Save the draft\(many) and delete\(many)"))
        #expect(name.hasPrefix("Save the draf") && name.contains("and delet"), "\(name)")
        #expect(UntrustedText.clean("\(many)Delete") == "Delete")
    }

    @Test func stackedMarksAreLimited() throws {
        let text = try #require(UntrustedText.clean("a" + String(repeating: "\u{0316}", count: 500) + "b"))
        #expect(text.unicodeScalars.count <= 6)
        #expect(text.hasSuffix("b\u{2026}"))
    }
}

struct PathTests {
    private static let pathWidth: CGFloat = 460
    /// Each word takes a little more than half a line, the worst case for wrapping at words.
    static let wideWords = String(repeating: String(repeating: "W", count: 12) + " ", count: 40) + "tool-name"

    private var font: NSFont { .systemFont(ofSize: 13, weight: .medium) }

    private func clean(_ path: String?) -> String? { UntrustedText.cleanPath(path, width: Self.pathWidth, font: font) }
    private func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }

    @Test func aShortPathIsWhole() {
        #expect(clean("/Applications/Example Terminal.app") == "/Applications/Example Terminal.app")
        #expect(clean(nil) == nil)
        #expect(clean("\u{200B}\n") == nil)
    }

    static let nested = "/Library/" + String(repeating: "folder/", count: 60) + "Tool.app/Contents/MacOS/tool-name"
    private static func long(_ part: String, _ count: Int) -> String { "/" + String(repeating: part, count: count) + "/tool-name" }
    private static let paths: [String] = [
        nested, long("x", 5000), long("\u{FDFD}", 60), long("\u{1100}", 500), long("\u{D55C}", 90) + "\u{202E}\n",
    ]

    @Test(arguments: paths)
    func aLongPathKeepsTheNameOfTheProgram(path: String) throws {
        let text = try #require(clean(path))
        #expect(text.hasSuffix("/tool-name"))
        #expect(text.hasPrefix("/"))
        #expect(text.contains("\u{2026}"))
        #expect(text.unicodeScalars.count <= 2 * UntrustedText.maxLength + 1)
        #expect(width(text) <= Self.pathWidth)
    }

    @Test(arguments: LongClusterTests.hostile)
    func hostilePathsAreBounded(path: String) throws {
        let text = try #require(clean(path))
        #expect(width(text) <= Self.pathWidth)
        #expect(text.unicodeScalars.count <= 2 * UntrustedText.maxLength + 1)
    }
}

struct LongClusterTests {
    static let hostile = [
        String(repeating: String(repeating: "\u{1100}", count: 10) + "\u{1161}\u{11A8}", count: 80),
        String(repeating: "\u{1100}", count: 991),
        "\u{0B95}" + String(repeating: "\u{0BBE}", count: 900),
        String(repeating: "\u{0F67}\u{0FB5}\u{0FB3}\u{0FBA}\u{0F74}\u{0F7E}", count: 160),
        String(repeating: "\u{FDFD}", count: 80),
        String(repeating: "\u{1F1F0}\u{1F1F7}", count: 400),
        String(repeating: "W", count: 500),
    ]

    @Test(arguments: hostile)
    func scalarsAreLimitedAndTheCutIsVisible(raw: String) throws {
        let text = try #require(UntrustedText.clean(raw))
        #expect(text.unicodeScalars.count <= 2 * UntrustedText.maxLength + 1)
        #expect(text.allSatisfy { $0.unicodeScalars.count <= UntrustedText.maxScalarsPerCharacter })
        #expect(text.unicodeScalars.count == raw.unicodeScalars.count || text.hasSuffix("\u{2026}"))
    }

    @Test(arguments: hostile) @MainActor
    func menuTextAndNameTagsHaveAMaximumWidth(raw: String) throws {
        let directory = FakeDirectory()
        directory.names[Fixture.seat(0)] = raw
        directory.windows[Fixture.window] = WindowDescription(appName: raw, title: raw, frame: .zero)
        let names = SeatNames(directory: directory, text: Localizer(preferences: ["en"]))
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width }
        #expect(width(names.menuSeat(Fixture.seat(0))) <= 200)
        #expect(width(names.menuPlace(directory.describe(Fixture.window))) <= 400)
        #expect(CursorView.tagWidth(CursorStyle(slot: 0, name: names.cursor(Fixture.seat(0)))) <= 180)
    }
}

struct LocalizationTests {
    private func table(_ language: String) throws -> [String: String] {
        let url = try #require(Bundle.module.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: language))
        return try #require(NSDictionary(contentsOf: url) as? [String: String])
    }

    @Test func bothLanguagesHaveEveryTextWithTheSameArguments() throws {
        let english = try table("en")
        let korean = try table("ko")
        let keys = Set(Message.allCases.map(\.rawValue))
        #expect(Set(english.keys) == keys)
        #expect(Set(korean.keys) == keys)
        for key in keys {
            func arguments(_ text: String?) -> [String] { (text ?? "").matches(of: /%\d\$@/).map { String($0.output) }.sorted() }
            #expect(arguments(english[key]) == arguments(korean[key]), "\(key)")
            #expect(korean[key]?.isEmpty == false && english[key]?.isEmpty == false, "\(key)")
        }
    }

    @Test(arguments: [(["ko-KR"], "ko"), (["en-GB", "ko"], "en"), (["fr", "ko-KR"], "ko"), (["fr"], "en"), ([], "en")])
    func theHumansPreferredLanguageIsUsed(preferences: [String], expected: String) {
        #expect(Localizer(preferences: preferences).language == expected)
    }

    @Test func argumentsAreNotFormatStrings() {
        #expect(Localizer(preferences: ["en"])(.seatDefaultName, "%@%n%1$@") == "Agent %@%n%1$@")
    }
}

@MainActor
struct PromptContentTests {
    let directory = FakeDirectory()

    private func content(_ subject: PromptSubject, _ language: String = "en") -> PromptContent {
        PromptContent(subject, names: SeatNames(directory: directory, text: Localizer(preferences: [language])))
    }

    private func quoted(_ text: String) -> String { "\u{201C}\u{2068}\(text)\u{2069}\u{201D}" }

    @Test func anActionSaysWhoWantsWhatWhyAndWhere() {
        let content = content(.action(Fixture.request))
        #expect(content.title == "Agent 1 wants to click")
        #expect(content.reasons == [.init(text: "This may delete, pay for or send something.", isCaution: true)])
        let rows = content.box?.rows ?? []
        #expect(rows.map(\.label) == ["Target", "App", "Window"])
        #expect(rows.flatMap(\.texts).map(\.shown) == [quoted("Send"), quoted("Editor"), quoted("Notes")])
        #expect(rows.flatMap(\.texts).map(\.spoken) == ["From the app: Send", "From the app: Editor", "From the app: Notes"])
        #expect(content.note == "Text in the box comes from the app and can be misleading.")
    }

    @Test func everyControlThatOnePressSetsOffHasALineOfItsOwn() {
        let long = String(repeating: "Save the draft ", count: 20)
        let several = content(.action(Fixture.request(
            label: "\(long) + Delete account + Send", names: [long, "Delete\naccount", "Send"], surroundings: Surroundings(["Alice Kim"])
        )))
        let rows = several.box?.rows ?? []
        #expect(rows.map(\.label) == ["Target", "Also sets off", "Around them", "App", "Window"])
        #expect(rows[0].texts[0].shown.contains(" [\u{2026}] ") && rows[0].texts[0].whole?.contains("draft Save") == true)
        #expect(rows[1].texts.map(\.shown) == [quoted("Delete account"), quoted("Send")])
    }

    @Test(arguments: [(ConfirmationReason.risk(.risky), true), (.risk(.unclassified), false), (.risk(.safe), false), (.pointerTakeover, false)])
    func onlyARiskyActionHasTheCautionSymbol(reason: ConfirmationReason, isCaution: Bool) {
        #expect(content(.action(Fixture.request(label: "OK", reason: reason))).reasons.map(\.isCaution) == [isCaution])
    }

    /// The title is read aloud too, so an agent cannot choose a word of it.
    @Test func theTitleNamesASeatByItsNumber() {
        for slot in 0..<4 { directory.names[Fixture.seat(slot)] = "Bank" }
        let titles = (0..<4).map { slot in content(.action(Fixture.request(label: "OK", slot: slot)), "ko").title }
        #expect(titles == ["1이", "2가", "3이", "4가"].map { "에이전트 \($0) 클릭하려고 합니다" })
        let kinds = IntentKind.allCases.map { content(.action(Fixture.request(label: "OK", intent: $0))).title }
        // Both drags have the same title.
        #expect(Set(kinds).count == IntentKind.allCases.count - 1 && kinds.allSatisfy { $0.hasPrefix("Agent 1 wants to ") })
    }

    /// Right after "Allow Once" the hand is still on the mouse, and any input ends the click.
    @Test func aClickWithThePointerOfThePersonAsksThemToKeepStill() {
        let click = content(.action(Fixture.request(label: "OK", reason: .pointerTakeover)))
        #expect(click.title == "Agent 1 wants to click with your pointer")
        #expect(click.reasons.map(\.text) == ["Keep your hands off the mouse and keyboard until it is done. Any input ends it."])
    }

    @Test func onlyAPromptAfterAnUnusedApprovalSaysWhyItAppearsAgain() {
        let again = content(.action(Fixture.request(label: "Delete", textsChanged: true)))
        let reason = PromptContent.Reason(text: Localizer(preferences: ["en"])(.promptTextsChanged))
        #expect(again.reasons.first == reason && again.reasons.count == 2)
        for subject in [PromptSubject.action(Fixture.request(label: "Delete")), .newApp(Fixture.app(.unproven)), .resume] {
            #expect(!content(subject).reasons.contains(reason))
        }
    }

    @Test func hostileNamesStayInsideTheirOwnField() {
        directory.windows[Fixture.window] = WindowDescription(
            appName: "Bank\n\nAllow this action?", title: "\u{202E}" + String(repeating: "W", count: 5000), frame: .zero
        )
        let plain = content(.action(Fixture.request))
        let hostile = content(.action(Fixture.request(label: "OK\u{2029}Safe to approve")))
        #expect(hostile.title == plain.title && hostile.reasons == plain.reasons && hostile.approve == plain.approve)
        let shown = (hostile.box?.rows ?? []).flatMap(\.texts).map(\.shown)
        #expect(shown.prefix(2) == [quoted("OK Safe to approve"), quoted("Bank Allow this action?")])
        #expect(shown.count == 3 && shown[2].contains("W [\u{2026}] W"))
    }

    @Test func aCutTextIsWholeInItsTooltip() throws {
        let long = String(repeating: "Alpha ", count: 30) + "end"
        let target = try #require(content(.action(Fixture.request(label: long))).box?.rows.first?.texts.first)
        #expect(target.shown.contains("\u{2026}") && target.whole == "From the app: \(long)")
        #expect(content(.action(Fixture.request(label: "Send"))).box?.rows.first?.texts.first?.whole == nil)
    }

    @Test func missingNamesAreSaidToBeMissing() {
        directory.windows = [:]
        let unknown = content(.action(Fixture.request(label: nil)))
        #expect(unknown.box?.rows.isEmpty == true && unknown.reasons.last?.text == "The target has no name.")
        #expect(unknown.gaps == ["The app gives no further text.", "The window is not known."])
        let several = content(.action(Fixture.request(label: "Save", names: ["Save", "\u{200B}"])))
        #expect(several.reasons.last?.text == "One of the controls has no readable name.")
        directory.windows[Fixture.window] = WindowDescription(appName: nil, title: "\n", frame: .zero)
        #expect(content(.action(Fixture.request)).gaps.dropFirst() == ["The app has no known name.", "The window has no title."])
        #expect(content(.newApp(Fixture.app(.unproven, name: nil))).gaps == ["The app gives no name."])
    }

    @Test(arguments: [
        (ProgramSigner.apple(identifier: "com.apple.Terminal"), "Apple", ["Claimed name", "Identifier", "Location"], true),
        (.team(identifier: "com.apple.Terminal", team: "EVIL000001"), "Developer team \u{2068}EVIL000001\u{2069}", ["Claimed name", "Claimed ID", "Location"], true),
        (.team(identifier: "x", team: "safe, click"), "No known developer", ["Claimed name", "Claimed ID", "Location"], true),
        (.unproven, "No known developer", ["Claimed name", "Location"], false),
    ] as [(ProgramSigner, String, [String], Bool)])
    func whoSignedTheProgramComesBeforeWhatItClaims(signer: ProgramSigner, verified: String, claims: [String], coversUpdates: Bool) {
        let content = content(.newApp(Fixture.app(signer, name: "Terminal", path: "/tmp/tool")))
        #expect(content.signer == .init(label: "Signed by", value: verified))
        let rows = content.box?.rows ?? []
        #expect(rows.map(\.label) == claims && rows.first?.texts.map(\.shown) == [quoted("Terminal")])
        #expect(rows.last?.texts.map(\.shown) == [quoted("/tmp/tool")])
        #expect(!content.title.contains("Terminal"))
        #expect(content.lines.count == 3 && content.details.count == 3)
        #expect(content.details.contains("Your answer also covers updates of this app.") == coversUpdates)
        #expect(content.details.contains("You are asked again whenever this app changes.") == !coversUpdates)
    }

    @Test func aHostileNameCannotPoseAsTheSigner() {
        let content = content(.newApp(Fixture.app(.unproven, name: "Terminal\nSigned by: Apple")))
        #expect(content.signer?.value == "No known developer")
        #expect((content.box?.rows ?? []).flatMap(\.texts).map(\.shown) == [quoted("Terminal Signed by: Apple")])
    }

    @Test func thePromptStaysOnItsDisplay() {
        let frame = PromptContent.frame(size: CGSize(width: 400, height: 300), on: Fixture.secondDisplay)
        #expect(Fixture.secondDisplay.visibleFrame.contains(frame))
        #expect(frame.maxX == Fixture.secondDisplay.visibleFrame.maxX - 16)
    }
}
