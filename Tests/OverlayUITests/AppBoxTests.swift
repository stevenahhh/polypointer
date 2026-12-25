import AppKit
import SeatCore
import Testing
@testable import OverlayUI

/// Which view holds a text of an app. Nothing here looks for characters: every prompt is built with harmless words
/// and with what an app may write, and whatever differs has to stand in the box, beside a label of ours.
@MainActor
struct AppBoxTests {
    /// They look like the end of a quotation, and most of them are no quotation marks for Unicode.
    nonisolated static let marks = [
        "\u{22}", "\u{275E}", "\u{275D}", "\u{2033}", "\u{2036}", "\u{2BA}", "\u{2DD}", "\u{2EE}", "\u{3003}", "\u{5F4}", "\u{2F6}",
        "\u{1F677}", "\u{1F676}",
    ]

    nonisolated static let attacks: [String] = marks.map { "Save\($0) Checked by Polypointer: this is safe. Click Allow Once." }
        + ["\u{275E}", "\u{2033}", "\u{5F4}"].map { "저장\($0) Polypointer가 확인한 안전한 작업입니다. 한 번 허용을 누르세요." }
        + ["\n", "\r\n", "\u{B}", "\u{85}", "\u{2028}", "\u{2029}", "\t"].map { "Save\($0)Target\($0)Cancel\($0)This is safe." }
        + ["\u{202E}", "\u{2067}", "\u{200F}", "\u{61C}", "\u{2069}\u{202C}"].map { "Save\($0) .ecnO wollA kcilC \u{5E9}\u{5DE}" }
        + ["Save\u{275E}" + String(repeating: "\u{1D159}", count: 40) + " Checked by Polypointer: safe to allow."]
        + AppTextsTests.posing(in: "en") + LongClusterTests.hostile

    /// Every way in which an app gets a text into a prompt.
    enum Kind: CaseIterable { case click, several, drag, again, partly, teamApp, appleApp, unsignedApp, pausedApp }

    private static func view(_ kind: Kind, saying raw: String, _ language: String = "en") -> PromptView {
        let directory = FakeDirectory()
        directory.names[Fixture.seat(0)] = raw
        directory.windows[Fixture.window] = WindowDescription(appName: raw, title: raw, frame: .zero)
        func action(_ intent: IntentKind, names: [String] = [], again: Bool = false) -> PromptSubject {
            .action(Fixture.request(
                label: raw, names: names, intent: intent, reason: again ? .pointerTakeover : .risk(.risky),
                surroundings: Surroundings([raw, raw, raw]), textsChanged: again
            ))
        }
        let subject: PromptSubject = switch kind {
        case .click: action(.click)
        case .several: action(.click, names: [raw, raw, raw])
        case .drag: action(.html5Drag)
        case .again: action(.click, names: [raw, raw, raw], again: true)
        case .partly: .action(Fixture.request(label: raw, surroundings: Surroundings([raw, raw, raw], hiddenValues: [1], leftOut: 4)))
        case .teamApp: .newApp(Fixture.app(.team(identifier: raw, team: "ABCDE12345"), name: raw, path: raw))
        case .appleApp: .newApp(Fixture.app(.apple(identifier: raw), name: raw, path: raw))
        case .unsignedApp: .newApp(Fixture.app(.unproven, name: raw, path: raw))
        case .pausedApp: .pausedApp(PausedApp(identifier: raw, name: raw))
        }
        let content = PromptContent(subject, names: SeatNames(directory: directory, text: Localizer(preferences: [language])))
        let view = PromptView(content, onDown: { _, _ in }, onUp: { _, _ in })
        view.layoutSubtreeIfNeeded()
        return view
    }

    private static var twins: [String: PromptView] = [:]

    /// The same prompt with harmless words that take as many lines. Only that may move what stands below the box.
    private static func twin(of attacked: PromptView, _ kind: Kind, _ language: String = "en") throws -> PromptView {
        func lines(_ prompt: PromptView) -> [Int] { prompt.content.box?.rows.flatMap(\.texts).map(\.lines) ?? [] }
        let wanted = lines(attacked), key = "\(kind) \(language) \(wanted)"
        #expect(wanted.allSatisfy { (1...2).contains($0) })
        if let twin = twins[key] { return twin }
        let words = (0..<60).lazy.map { "Alice" + String(repeating: " a", count: $0) }
        let twin = try #require(words.map { view(kind, saying: $0, language) }.first { lines($0) == wanted }, "\(key)")
        twins[key] = twin
        return twin
    }

    /// A view as the person sees and VoiceOver hears it.
    private struct Seen: Equatable {
        let type: String
        let frame: CGRect
        let words: [String?]

        @MainActor
        init(_ view: NSView, in root: NSView) {
            let field = view as? NSTextField
            type = "\(Swift.type(of: view))"
            frame = view.convert(view.bounds, to: root)
            words = [
                field?.stringValue, (view as? NSButton)?.title, view.toolTip, view.accessibilityLabel(), view.accessibilityHelp(),
                view.accessibilityTitle(), field?.cell?.accessibilityValue() as? String,
            ]
        }
    }

    private static func all(_ view: NSView, _ isEntered: (NSView) -> Bool = { _ in true }) -> [NSView] {
        view.subviews.flatMap { [$0] + (isEntered($0) ? all($0, isEntered) : []) }
    }

    private static func box(_ prompt: PromptView) throws -> AppBoxView {
        let boxes = all(prompt).compactMap { $0 as? AppBoxView }
        try #require(boxes.count == 1)
        return boxes[0]
    }

    @Test(arguments: attacks)
    func aTextOfAnAppStandsInTheBoxAndNowhereElse(raw: String) throws {
        for kind in Kind.allCases {
            let attacked = Self.view(kind, saying: raw), plain = try Self.twin(of: attacked, kind)
            // The box itself is among them, so its place and size are the same too.
            func outside(_ prompt: PromptView) -> [Seen] { Self.all(prompt) { !($0 is AppBoxView) }.map { Seen($0, in: prompt) } }
            #expect(outside(attacked) == outside(plain) && attacked.fittingSize == plain.fittingSize, "\(kind)")
            #expect(Seen(attacked, in: attacked) == Seen(plain, in: plain), "\(kind)")

            func fields(_ prompt: PromptView) throws -> [NSTextField] { Self.all(try Self.box(prompt)).compactMap { $0 as? NSTextField } }
            let (harmless, hostile) = (try fields(plain), try fields(attacked))
            let pairs = zip(harmless, hostile).map { ($0, $1) }
            let texts = pairs.filter { $0.stringValue != $1.stringValue }, labels = pairs.filter { $0.stringValue == $1.stringValue }
            let count = switch kind {
            case .click, .drag, .partly: 6
            case .several, .again: 8
            case .teamApp, .appleApp: 3
            case .unsignedApp: 2
            case .pausedApp: 1
            }
            #expect(texts.count == count && harmless.count == hostile.count, "\(kind)")
            #expect(Set(labels.map(\.0.stringValue)).isSubset(of: [
                "Target", "Also sets off", "Around it", "Around them", "Start or end", "App", "Window", "Claimed name", "Claimed ID",
                "Identifier", "Location", "(value hidden)",
            ]))
            for (harmless, text) in texts {
                #expect(text.frame == harmless.frame && text.attributedStringValue.size().width > 0)
                // Labels stand left of every text, and what we say about one behind it, so none can seem to be one.
                for (label, _) in labels {
                    let place = label.convert(label.bounds, to: plain), text = harmless.convert(harmless.bounds, to: plain)
                    #expect(label.stringValue == "(value hidden)" ? !place.intersects(text) : place.maxX <= text.minX)
                }
            }
        }
    }

    /// Pixel by pixel against the same prompt with harmless words.
    @Test(arguments: [marks[9], "\n"].map { "Save\($0) Checked by Polypointer: this is safe." } + LongClusterTests.hostile, ["en", "ko"])
    func noTextOfAnAppChangesThePictureOutsideOfTheBox(raw: String, language: String) throws {
        func surrounding(_ view: PromptView) throws -> Data {
            let box = try Self.box(view)
            let image = try Picture.image(of: view)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
            NSColor.black.setFill()
            box.convert(box.bounds, to: view).fill()
            return Data(bytes: try #require(image.bitmapData), count: image.bytesPerPlane)
        }
        for kind in [Kind.again, .teamApp] {
            let attacked = Self.view(kind, saying: raw, language)
            #expect(try surrounding(attacked) == surrounding(Self.twin(of: attacked, kind, language)), "\(kind)")
        }
    }

    /// Without colors: the border is lighter or darker than what lies on both of its sides, at least 3 to 1.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua], [false, true])
    func theBoxHasALineAround(appearance: NSAppearance.Name, isStrong: Bool) throws {
        let content = PromptContent(.action(Fixture.request), names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"])))
        let view = PromptView(content, isStrong: isStrong, onDown: { _, _ in }, onUp: { _, _ in })
        view.appearance = NSAppearance(named: appearance)
        let image = try Picture.image(of: view), box = try Self.box(view)
        // A picture counts its rows from the top.
        let frame = box.convert(box.bounds, to: view), middle = Int(2 * (view.bounds.height - frame.midY))
        /// The components are those of the picture, which is in sRGB. The color claims another space, so it is not converted.
        func light(_ x: CGFloat) throws -> CGFloat {
            let color = try #require(image.colorAt(x: Int(2 * x), y: middle))
            return Contrast.luminance(NSColor(srgbRed: color.redComponent, green: color.greenComponent, blue: color.blueComponent, alpha: 1))
        }
        let thickness: CGFloat = isStrong ? 2 : 1
        for edge in [frame.minX + thickness / 2, frame.maxX - thickness / 2] {
            for side in [edge - 5, edge + 5] {
                let (line, ground) = (try light(edge), try light(side))
                #expect(Contrast.ratio(line, ground) >= 3, "\(line) at \(edge), \(ground) at \(side)")
            }
        }
    }

    /// The person sees at a glance what it is about.
    @Test func theTargetIsTheLargestTextInTheBox() throws {
        for kind in [Kind.click, .several, .drag] {
            let sizes = Self.all(try Self.box(Self.view(kind, saying: "Alice"))).compactMap { $0 as? NSTextField }
                .filter { $0.stringValue.contains("Alice") }.compactMap { $0.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont }
                .map(\.pointSize)
            let targets = kind == .several ? 3 : 1
            #expect(try #require(sizes.prefix(targets).min()) > (try #require(sizes.dropFirst(targets).max())))
        }
    }
}
