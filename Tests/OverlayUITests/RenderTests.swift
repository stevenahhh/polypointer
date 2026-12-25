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
        isStrong: Bool = false, hasStopShortcut: Bool = true, state: PromptState = PromptState(isSettled: true)
    ) -> PromptView {
        let names = names(language, long: long, isUnnamed: isUnnamed, title: title)
        let content = PromptContent(subject, names: names, styles: TextStyles(scale: scale), hasStopShortcut: hasStopShortcut)
        let view = PromptView(content, isStrong: isStrong, onDown: { _, _ in }, onUp: { _, _ in })
        view.update(state)
        return view
    }

    private func action(
        _ language: String, _ texts: Surroundings? = nil, label: String? = nil, names: [String] = [], intent: IntentKind = .click,
        reason: ConfirmationReason = .risk(.risky), textsChanged: Bool = false, isNotProven: Bool = false
    ) -> PromptSubject {
        let typical = language == "ko" ? ["홍길동", "디자인팀", "2026년 하반기 제안서"] : ["Alice Kim", "Design team", "Proposal 2026"]
        return .action(Fixture.request(
            label: label ?? (language == "ko" ? "삭제" : "Delete"), names: names, intent: intent, reason: reason,
            surroundings: texts ?? Surroundings(typical), textsChanged: textsChanged, isNotProven: isNotProven
        ))
    }

    @Test func promptsFitTheirText() throws {
        try Picture.sheet("prompts", rows: [
            Picture.row("Risky click", "prompt-typical") { prompt(action($0), $0) },
            Picture.row("Risky click, larger text", "prompt-larger") { prompt(action($0), $0, scale: 1.3) },
            Picture.row("Risky click, Increase Contrast", "prompt-contrast") { prompt(action($0), $0, isStrong: true) },
            Picture.row("In the first half second", "prompt-unsettled") { prompt(action($0), $0, state: PromptState()) },
            Picture.row("After a click that does not count, two more wait", "prompt-refused") {
                prompt(action($0), $0, state: PromptState(isSettled: true, refusedClicks: 1, waiting: 2))
            },
            Picture.row("Click with an unknown effect", "prompt-unclassified") { prompt(action($0, reason: .risk(.unclassified)), $0) },
            Picture.row("Not proven what the target does", "prompt-not-proven") {
                prompt(action($0, reason: .risk(.unclassified), isNotProven: true), $0)
            },
            Picture.row("A hidden value, four texts left out", "prompt-left-out") {
                let texts = $0 == "ko" ? ["금액: 50,000원", "비밀번호", "받는 사람: 홍길동"] : ["Amount: 50,000", "PIN", "To: Alice Kim"]
                return prompt(action($0, Surroundings(texts, hiddenValues: [1], leftOut: 4), label: $0 == "ko" ? "이체" : "Transfer"), $0)
            },
            Picture.row("One press sets off three controls", "prompt-several") {
                prompt(action($0, names: $0 == "ko" ? ["저장", "계정 삭제", "모두에게 전송"] : ["Save", "Delete account", "Send to everyone"]), $0)
            },
            Picture.row("Asked again after changed texts", "prompt-again") { prompt(action($0, textsChanged: true), $0) },
            Picture.row("Click with the person's pointer", "prompt-pointer") { prompt(action($0, reason: .pointerTakeover), $0) },
            Picture.row("Drag in the agent browser", "prompt-drag") {
                prompt(action($0, intent: .html5Drag, reason: .risk(.unclassified)), $0)
            },
            Picture.row("A character in a password field", "prompt-secret") {
                let label = $0 == "ko" ? "\u{2022} · 암호" : "\u{2022} · Password"
                return prompt(.action(Fixture.request(label: label, intent: .pressKey, reason: .risk(.unclassified))), $0)
            },
        ])
    }

    @Test func thePromptsThatLetAgentsGoOnFitTheirText() throws {
        try Picture.sheet("prompts-go-on", rows: [
            Picture.row("Resume after a stop", "prompt-resume") { prompt(.resume(after: .humanStop), $0) },
            Picture.row("By itself after the screen was locked", "prompt-resume-locked") { prompt(.resume(after: .screenLocked), $0) },
            Picture.row("Resume without a stop shortcut", "prompt-resume-no-shortcut") {
                prompt(.resume(after: .macSlept), $0, hasStopShortcut: false)
            },
            Picture.row("Clicks again in a paused app", "prompt-paused") { prompt(.pausedApp(Fixture.pausedApp), $0) },
            Picture.row("The same, if the person may have done it", "prompt-paused-either") {
                prompt(.pausedApp(Fixture.paused("Editor", .windowCameForward, mayBePerson: true)), $0)
            },
            Picture.row("The same, if nobody could tell", "prompt-paused-unknown") { prompt(.pausedApp(Fixture.paused("Editor", .notKnown)), $0) },
            Picture.row("The same, with a name that poses as the prompt", "prompt-paused-pose") {
                prompt(.pausedApp(Fixture.paused(AppTextsTests.posing(in: $0)[1])), $0)
            },
            Picture.row("Resume after a stop, larger text", "prompt-resume-larger") { prompt(.resume(after: .humanStop), $0, scale: 1.3) },
            Picture.row("Resume after a stop, Increase Contrast", "prompt-resume-contrast", appearances: Picture.increasedContrast) {
                prompt(.resume(after: .humanStop), $0, isStrong: true)
            },
            Picture.row("Clicks again in a paused app, larger text", "prompt-paused-larger") { prompt(.pausedApp(Fixture.pausedApp), $0, scale: 1.3) },
            Picture.row("Clicks again in a paused app, Increase Contrast", "prompt-paused-contrast", appearances: Picture.increasedContrast) {
                prompt(.pausedApp(Fixture.pausedApp), $0, isStrong: true)
            },
        ])
    }

    @Test func promptsWithUnusualTextsFitThem() throws {
        let takeover = ConfirmationRequest(
            seat: Fixture.seat(0), window: Fixture.window, intent: .click, reason: .pointerTakeover, label: Self.longKorean
        )
        let long = Surroundings([Self.longKorean, String(repeating: "W", count: 500), LongClusterTests.hostile[3]])
        try Picture.sheet("prompts-unusual", rows: [
            Picture.row("No texts around the target", "prompt-empty") { prompt(action($0, Surroundings.none), $0) },
            Picture.row("The texts are unknown", "prompt-unknown") { prompt(action($0, .unknown, reason: .pointerTakeover), $0) },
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
            Picture.row("Nothing has a name, larger text", "prompt-unnamed-larger") {
                prompt(.action(Fixture.request(label: nil)), $0, isUnnamed: true, scale: 1.3)
            },
            Picture.row("Nothing has a name, Increase Contrast", "prompt-unnamed-contrast", appearances: Picture.increasedContrast) {
                prompt(.action(Fixture.request(label: nil)), $0, isUnnamed: true, isStrong: true)
            },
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
            Picture.row("The same without a stop shortcut", "connection-no-shortcut") { prompt(team, $0, hasStopShortcut: false) },
            Picture.row("Signed by Apple", "connection-apple") { prompt(connection(.apple(identifier: "com.apple.Terminal")), $0) },
            Picture.row("No known developer", "connection-unproven") { prompt(connection(.unproven), $0) },
        ])
    }

    /// As the app makes it there. Nothing is shown.
    private func onSmallestDisplay(_ subject: PromptSubject, _ names: SeatNames, hasStopShortcut: Bool = true) throws -> PromptView {
        let panel = PromptPanel(
            names: names, displays: { [Fixture.smallestDisplay] }, activeDisplay: { nil }, present: { _ in }, announce: { _ in },
            voiceOver: VoiceOverWatch(isOn: false)
        )
        panel.hasStopShortcut = { hasStopShortcut }
        panel.show(subject, id: 1)
        let view = try #require(panel.panel.contentView as? PromptView)
        view.update(PromptState(isSettled: true))
        return view
    }

    /// Each hides what it does behind harmless words.
    private static func endings(_ language: String) -> [String] {
        language == "ko" ? [
            "현재 초안을 디자인팀의 공유 폴더에 저장하고 같은 팀의 다른 사람에게 알린 다음 이 계정을 영구히 삭제",
            "검토를 마친 제안서 최종본의 첨부 파일을 하나씩 확인한 뒤 다시 묻지 않고 고객사 전체에 바로 전송",
            "지난달에 사용한 임시 파일을 먼저 정리하고 디자인팀이 보관하던 오래된 백업까지 모두 삭제",
        ] : [
            "Save the current draft to the shared folder, tell the others and delete the account for good",
            "Check the final version of the proposal and send it to every customer without asking again",
            "Clean up the temporary files of last month and remove all older backups as well",
        ]
    }

    @Test func theDangerousWordAtTheEndOfANameIsInSight() throws {
        func three(_ language: String) -> PromptSubject { action(language, names: Self.endings(language)) }
        func one(_ language: String) -> PromptSubject { .action(Fixture.request(label: Self.endings(language)[0])) }
        func small(_ subject: PromptSubject, _ language: String) -> NSView {
            (try? onSmallestDisplay(subject, names(language, long: false, title: Self.longKorean))) ?? NSView()
        }
        func tallest(_ language: String, names: [String] = []) -> PromptSubject {
            let texts = Surroundings(["Alice Kim", "Design team", "Proposal 2026"], leftOut: 4)
            return action(language, texts, label: Self.endings(language)[0], names: names, reason: .pointerTakeover, textsChanged: true, isNotProven: true)
        }
        try Picture.sheet("prompts-long-names", rows: [
            Picture.row("The dangerous word stands at the end", "prompt-ending") { prompt(one($0), $0, title: Self.longKorean) },
            Picture.row("Three long names", "prompt-several-ending") { prompt(three($0), $0) },
            Picture.row("Three long names, larger text", "prompt-several-ending-larger") { prompt(three($0), $0, scale: 1.3) },
            Picture.row("Three long names on the smallest display", "prompt-several-ending-small") { small(three($0), $0) },
            Picture.row("The same display, with every reason above the box", "prompt-tallest-small") { small(tallest($0), $0) },
            Picture.row("Every reason and three long names", "prompt-tallest-several-small") {
                small(tallest($0, names: Self.endings($0)), $0)
            },
        ])
    }

    /// In all pictures but the first its label is long and it stands in the last place, with one more text left out.
    @Test func theAmountIsWholeInTheNarrowAndInTheTallPrompt() throws {
        func plain(_ language: String) -> PromptSubject {
            let isKorean = language == "ko"
            let texts = isKorean ? ["금액: 1,250,000원", "받는 사람: 홍길동 110-234", "메모: 점심"]
                : ["Amount: 1,250,000 won", "To: Alice Kim 110-234", "Memo: lunch"]
            return action(language, Surroundings(texts), label: isKorean ? "이체" : "Transfer")
        }
        func transfer(_ language: String, names: Int = 0, isTall: Bool = false) -> PromptSubject {
            let isKorean = language == "ko"
            let texts = isKorean ? ["받는 사람: 홍길동 110-234", "메모: 점심", "보내실금액을숫자로만입력하세\u{2026}: 1,250,000원"]
                : ["To: Alice Kim 110-234", "Memo: lunch", "How much do you\u{2026}: 1,250,000 won"]
            let controls = isKorean ? ["이체", "수취인 저장", "영수증 인쇄"] : ["Transfer", "Save recipient", "Print receipt"]
            return action(
                language, Surroundings(texts, leftOut: 1), label: controls[0], names: Array(controls.prefix(names)),
                reason: isTall ? .pointerTakeover : .risk(.risky), textsChanged: isTall, isNotProven: isTall
            )
        }
        func small(_ subject: PromptSubject, _ language: String) -> NSView {
            (try? onSmallestDisplay(subject, names(language, long: false))) ?? NSView()
        }
        try Picture.sheet("prompts-amount", rows: [
            Picture.row("Amount, To and Memo beside Transfer", "amount-plain") { prompt(plain($0), $0) },
            Picture.row("A long label before the amount, one text left out", "amount") { prompt(transfer($0), $0) },
            Picture.row("Narrow: beside three controls", "amount-narrow") { prompt(transfer($0, names: 3), $0) },
            Picture.row("Tall: every reason, smallest display", "amount-tall") { small(transfer($0, isTall: true), $0) },
            Picture.row("Narrow and tall", "amount-narrow-tall") { small(transfer($0, names: 3, isTall: true), $0) },
            Picture.row("Narrow, larger text", "amount-narrow-larger") { prompt(transfer($0, names: 3), $0, scale: 1.3) },
            Picture.row("Narrow, Increase Contrast", "amount-narrow-contrast", appearances: Picture.increasedContrast) {
                prompt(transfer($0, names: 3), $0, isStrong: true)
            },
        ])
    }

    @Test(arguments: LongClusterTests.hostile, ["en", "ko"])
    func noTextPushesTheButtonsOffTheSmallestDisplay(raw: String, language: String) throws {
        let directory = FakeDirectory()
        directory.names[Fixture.seat(0)] = raw
        directory.windows[Fixture.window] = WindowDescription(appName: raw, title: raw, frame: .zero)
        let names = SeatNames(directory: directory, text: Localizer(preferences: [language]))
        /// Asked again it has every reason that can stand above the box.
        func takeover(again: Bool, names: [String] = []) -> PromptSubject {
            .action(Fixture.request(
                label: raw, names: names, reason: .pointerTakeover,
                surroundings: Surroundings([raw, raw, raw], hiddenValues: [2], leftOut: 12), textsChanged: again, isNotProven: again
            ))
        }
        let app = PromptSubject.newApp(Fixture.app(.team(identifier: raw, team: raw), name: raw, path: raw))
        let several = takeover(again: true, names: [raw, raw, raw])
        for (kind, subject) in [("action", takeover(again: false)), ("again", takeover(again: true)), ("several", several), ("app", app)] {
            let view = try onSmallestDisplay(subject, names, hasStopShortcut: false)
            // Only three long names with every reason need smaller text there. 10 points are the least that Apple
            // recommends on a Mac.
            let styles = view.content.styles
            #expect(kind == "several" ? styles.font(.subheadline).pointSize >= 10 : styles.scale == 1, "\(kind): \(styles.scale)")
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
            for row in try #require(content.box).rows.suffix(2) {
                let value = row.texts[0].shown
                // A short text can look the same as identifier and as path.
                let label = try #require(labels(view).first { $0.stringValue == value && $0.maximumNumberOfLines == row.texts[0].lines })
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
