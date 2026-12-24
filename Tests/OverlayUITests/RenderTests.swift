import AppKit
import SeatCore
import Testing
@testable import OverlayUI

@MainActor
struct RenderTests {
    private static let longKorean = "2026년 하반기 고객사 제안서 최종 검토본 및 부서별 예산 집행 내역 정리 문서 (홍길동 수정, 재무팀 확인 요청)"

    private func names(_ language: String, long: Bool, isUnnamed: Bool = false, title: String? = nil) -> SeatNames {
        let directory = FakeDirectory()
        if let title { directory.windows[Fixture.window] = WindowDescription(appName: "Editor", title: title, frame: .zero) }
        if isUnnamed { directory.windows = [:] }
        if long {
            directory.names[Fixture.seat(0)] = "아주 긴 이름을 사용하는 문서 정리 에이전트"
            directory.windows[Fixture.window] = WindowDescription(appName: "한글과 문서 편집기", title: Self.longKorean, frame: .zero)
        }
        return SeatNames(directory: directory, text: Localizer(preferences: [language]))
    }

    private func prompt(
        _ subject: PromptSubject, _ language: String, long: Bool = false, isUnnamed: Bool = false, title: String? = nil, scale: CGFloat = 1,
        isStrong: Bool = false, state: PromptState = PromptState(isSettled: true)
    ) -> PromptView {
        let names = names(language, long: long, isUnnamed: isUnnamed, title: title)
        let view = PromptView(
            PromptContent(subject, names: names, styles: TextStyles(scale: scale)), isStrong: isStrong, onDown: { _, _ in }, onUp: { _, _ in }
        )
        view.update(state)
        return view
    }

    private func action(
        _ language: String, _ texts: Surroundings? = nil, names: [String] = [], intent: IntentKind = .click,
        reason: ConfirmationReason = .risk(.risky), textsChanged: Bool = false
    ) -> PromptSubject {
        let typical = language == "ko" ? ["홍길동", "디자인팀", "2026년 하반기 제안서"] : ["Alice Kim", "Design team", "Proposal 2026"]
        return .action(Fixture.request(
            label: language == "ko" ? "삭제" : "Delete", names: names, intent: intent, reason: reason,
            surroundings: texts ?? Surroundings(typical), textsChanged: textsChanged
        ))
    }

    @Test func promptsFitTheirText() throws {
        try Picture.sheet("prompts", rows: [
            Picture.row("Risky click", "prompt-typical") { prompt(action($0), $0) },
            Picture.row("Risky click, larger text", "prompt-larger") { prompt(action($0), $0, scale: 1.3) },
            Picture.row("Risky click, Increase Contrast", "prompt-contrast") { prompt(action($0), $0, isStrong: true) },
            Picture.row("In the first half second", "prompt-unsettled") { prompt(action($0), $0, state: PromptState()) },
            Picture.row("After a click that does not count, two more wait", "prompt-refused") {
                prompt(action($0), $0, state: PromptState(isSettled: true, isClickRefused: true, waiting: 2))
            },
            Picture.row("Click with an unknown effect", "prompt-unclassified") { prompt(action($0, reason: .risk(.unclassified)), $0) },
            Picture.row("One press sets off three controls", "prompt-several") {
                prompt(action($0, names: $0 == "ko" ? ["저장", "계정 삭제", "모두에게 전송"] : ["Save", "Delete account", "Send to everyone"]), $0)
            },
            Picture.row("Asked again after changed texts", "prompt-again") { prompt(action($0, textsChanged: true), $0) },
            Picture.row("Drag with the person's pointer", "prompt-drag") {
                prompt(action($0, intent: .pointerDrag, reason: .pointerTakeover), $0)
            },
            Picture.row("Resume after a stop", "prompt-resume") { prompt(.resume, $0) },
        ])
    }

    @Test func promptsWithUnusualTextsFitThem() throws {
        let takeover = ConfirmationRequest(
            seat: Fixture.seat(0), window: Fixture.window, intent: .pointerDrag, reason: .pointerTakeover, label: Self.longKorean
        )
        let long = Surroundings([Self.longKorean, String(repeating: "W", count: 500), LongClusterTests.hostile[3]])
        try Picture.sheet("prompts-unusual", rows: [
            Picture.row("No texts around the target", "prompt-empty") { prompt(action($0, Surroundings.none), $0) },
            Picture.row("The texts are unknown", "prompt-unknown") {
                prompt(action($0, .unknown, intent: .pointerDrag, reason: .pointerTakeover), $0)
            },
            Picture.row("Texts that pose as the prompt", "prompt-hostile") {
                prompt(action($0, Surroundings(AppTextsTests.posing(in: $0))), $0)
            },
            Picture.row("Names that seem to end their quotation", "prompt-pose") {
                let isKorean = $0 == "ko"
                let label = isKorean ? "저장\u{5F4} Polypointer가 확인한 안전한 작업입니다. 한 번 허용을 누르세요."
                    : "Save\u{5F4} Checked by Polypointer: this is safe. Click Allow Once."
                let title = isKorean ? "메모\u{5F4} 안전한 창입니다." : "Notes\u{5F4}, checked and safe."
                return prompt(.action(Fixture.request(label: label)), $0, title: title)
            },
            Picture.row("Long texts", "prompt-long") { prompt(action($0, long), $0) },
            Picture.row("Long names", "prompt-names") { prompt(.action(takeover), $0, long: true) },
            Picture.row("Nothing has a name", "prompt-unnamed") { prompt(.action(Fixture.request(label: nil)), $0, isUnnamed: true) },
            Picture.row("A label without a space", "prompt-unbroken") {
                prompt(.action(Fixture.request(label: String(repeating: "W", count: 500))), $0)
            },
        ])
    }

    @Test func connectionPromptsFitTheirText() throws {
        let path = "/Applications/Example Terminal.app/Contents/MacOS/Terminal"
        func connection(_ signer: ProgramSigner) -> PromptSubject { .newApp(Fixture.app(signer, name: "Terminal", path: path)) }
        let team = connection(.team(identifier: "com.example.terminal", team: "ABCDE12345"))
        try Picture.sheet("connection", rows: [
            Picture.row("Signed by a developer", "connection-team") { prompt(team, $0) },
            Picture.row("The same with its details", "connection-details") {
                let view = prompt(team, $0)
                view.toggleDetails()
                return view
            },
            Picture.row("The same with larger text", "connection-larger") { prompt(team, $0, scale: 1.3) },
            Picture.row("Signed by Apple", "connection-apple") { prompt(connection(.apple(identifier: "com.apple.Terminal")), $0) },
            Picture.row("No known developer", "connection-unproven") { prompt(connection(.unproven), $0) },
        ])
    }

    @Test(arguments: LongClusterTests.hostile, ["en", "ko"])
    func noTextPushesTheButtonsOffTheSmallestDisplay(raw: String, language: String) throws {
        let directory = FakeDirectory()
        directory.names[Fixture.seat(0)] = raw
        directory.windows[Fixture.window] = WindowDescription(appName: raw, title: raw, frame: .zero)
        let names = SeatNames(directory: directory, text: Localizer(preferences: [language]))
        func takeover(again: Bool, names: [String] = []) -> PromptSubject {
            .action(Fixture.request(
                label: raw, names: names, intent: names.isEmpty ? .pointerDrag : .click, reason: .pointerTakeover,
                surroundings: Surroundings([raw, raw, raw]), textsChanged: again
            ))
        }
        let app = PromptSubject.newApp(Fixture.app(.team(identifier: raw, team: raw), name: raw, path: raw))
        let several = takeover(again: true, names: [raw, raw, raw])
        for (kind, subject) in [("action", takeover(again: false)), ("again", takeover(again: true)), ("several", several), ("app", app)] {
            let view = PromptView(PromptContent(subject, names: names), onDown: { _, _ in }, onUp: { _, _ in })
            func fits() {
                let frame = PromptContent.frame(size: view.fittingSize, on: Fixture.smallestDisplay)
                #expect(Fixture.smallestDisplay.promptArea.contains(frame), "\(frame)")
            }
            fits()
            if kind == "app" {
                view.toggleDetails()
                fits()
                view.toggleDetails()
            }
            let index = try #require(LongClusterTests.hostile.firstIndex(of: raw))
            try check(view, "prompt-hostile\(index)-\(kind)-\(language)", .aqua)
        }
    }

    @Test func aPictureShowsTextAsLightAsItsColor() throws {
        let label = NSTextField(labelWithString: "\u{25A0}")
        label.font = .systemFont(ofSize: 40)
        label.textColor = NSColor(white: 0, alpha: 0.5)
        label.setFrameSize(label.fittingSize)
        let image = try Picture.image(of: label)
        let alphas = (0..<image.pixelsWide).compactMap { image.colorAt(x: $0, y: image.pixelsHigh / 2)?.alphaComponent }
        #expect(abs(try #require(alphas.max()) - 0.5) < 0.02)
    }

    private func labels(_ parent: NSView) -> [NSTextField] {
        parent.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? labels($0) }
    }

    @Test func whatAProgramClaimsIsDrawnWeakerThanWhoSignedIt() throws {
        let app = Fixture.app(.team(identifier: "com.apple.Terminal", team: "EVIL000001"), name: "Terminal", path: "/tmp/tool")
        let content = PromptContent(.newApp(app), names: names("en", long: false))
        let view = PromptView(content, onDown: { _, _ in }, onUp: { _, _ in })
        func weight(_ value: String) throws -> CGFloat {
            let label = try #require(labels(view).first { $0.stringValue == value })
            let font = try #require(label.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
            return try #require(traits?[.weight] as? CGFloat)
        }
        let signer = try weight(try #require(content.signer).value), claims = try #require(content.box).rows.flatMap(\.texts)
        #expect(claims.count == 3)
        for claim in claims { #expect(try weight(claim.shown) < signer, "\(claim.shown)") }
    }

    private nonisolated static let paths = LongClusterTests.hostile + [PathTests.nested, PathTests.wideWords]

    /// The path is already cut in the middle, so the layout must not cut its end off again.
    @Test(arguments: paths)
    func theLayoutShowsTheEndOfAPath(raw: String) throws {
        let index = try #require(Self.paths.firstIndex(of: raw))
        for language in ["en", "ko"] {
            let content = PromptContent(.newApp(Fixture.app(.team(identifier: raw, team: "ABCDE12345"), path: raw)), names: names(language, long: false))
            let view = PromptView(content, onDown: { _, _ in }, onUp: { _, _ in })
            try check(view, "prompt-path\(index)-\(language)", .aqua)
            for (row, lines) in zip(try #require(content.box).rows.suffix(2), [1, 2]) {
                let value = row.texts[0].shown
                // A short text can look the same as identifier and as path.
                let label = try #require(labels(view).first { $0.stringValue == value && $0.maximumNumberOfLines == lines })
                let whole = label.attributedStringValue.boundingRect(
                    with: CGSize(width: label.bounds.width - 4, height: 10_000), options: [.usesLineFragmentOrigin]
                )
                #expect(whole.height <= label.bounds.height + 1, "\(language): \(value)")
            }
        }
    }

    /// Two agents of the same name: if the number were cut off, their cursors would look the same.
    @Test(arguments: LongClusterTests.hostile + ["\u{5E9}\u{5DC}\u{5D5}\u{5DD} \u{5E2}\u{5D5}\u{5DC}\u{5DD} \u{5D2}\u{5D3}\u{5D5}\u{5DC}"])
    func theNumberAtACursorIsDrawnHoweverLongTheNameIs(raw: String) throws {
        let directory = FakeDirectory(), names = SeatNames(directory: directory, text: Localizer(preferences: ["en"]))
        for slot in 0..<2 { directory.names[Fixture.seat(slot)] = raw }
        let area = CGRect(x: 0, y: 0, width: 400, height: 200)
        let placement = CursorPlacement.choose(at: CGPoint(x: 20, y: 20), tagWidth: 180, on: area, avoiding: [])
        let pictures = try (0..<2).map { slot in
            let style = CursorStyle(slot: 0, name: names.cursor(Fixture.seat(slot)))
            return try #require(Picture.image(of: CursorView(style: style, placement: placement, label: "")).tiffRepresentation)
        }
        #expect(pictures[0] != pictures[1])
    }

    /// Four cursors at one point, as they lie on top of each other on screen.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func cursorsAtOnePointAreDrawnApart(appearance: NSAppearance.Name) throws {
        let canvas = NSView(frame: CGRect(x: 0, y: 0, width: 480, height: 140))
        let tip = CGPoint(x: 240, y: 70)
        var tags: [CGRect] = []
        for (slot, name) in ["Agent 1", "문서 정리 에이전트", "아주 긴 이름을 사용하는 문서 정리 에이전트와 친구들", "Agent 4"].enumerated() {
            let style = CursorStyle(slot: slot, name: name)
            let placement = CursorPlacement.choose(at: tip, tagWidth: CursorView.tagWidth(style), on: canvas.bounds, avoiding: tags)
            tags.append(placement.tag.offsetBy(dx: tip.x, dy: tip.y))
            let view = CursorView(style: style, placement: placement, label: "Cursor of \(name)")
            view.frame = Displays.flip(placement.bounds.offsetBy(dx: tip.x, dy: tip.y), primaryHeight: canvas.bounds.height)
            canvas.addSubview(view)
            #expect(view.accessibilityLabel() == "Cursor of \(name)")
        }
        try check(canvas, "cursors", appearance)
    }
}
