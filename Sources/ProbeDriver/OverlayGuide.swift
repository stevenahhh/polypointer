import AppKit

enum GuideButton: String, CaseIterable, Sendable {
    case start = "시작", skip = "건너뛰기", goOn = "계속", heard = "모두 들렸음", notHeard = "안 들린 것이 있음", close = "닫기"
}

/// One page of the guide. The words are those of the script for the owner in the evidence of todo 10.
struct GuidePage: Sendable {
    let title: String
    let text: String
    var buttons: [GuideButton] = []
    var hasField = false
    /// How often the owner clicks here, buttons of the guide included.
    var clicks = 0...0

    static func start(_ duration: String) -> GuidePage {
        GuidePage(
            title: "승인 창 시험 안내", text: """
            "시작"을 클릭하세요. 그다음부터 이 창이 할 일을 하나씩 보여 줍니다. \(duration)

            승인 창은 화면 오른쪽 위에 나타납니다. 시험용이라서 무엇을 눌러도 실제 작업은 실행하지 않습니다.

            "다시"가 보이면 같은 동작을 한 번 더 해 주세요.
            """, buttons: [.start], clicks: 1...1)
    }
    static let clicksDuration = "5분 정도 걸리고, 클릭은 12~17번입니다. 끝에 창을 닫을 때 한 번 더 클릭합니다. 두 번 클릭은 2번으로 셌습니다."
    static let screenDuration = "10분 정도 걸리고, 클릭은 10번 안팎입니다. 끝에 창을 닫을 때 한 번 더 클릭합니다."
    static let wait = GuidePage(title: "준비 중", text: "잠시 기다려 주세요.")
    /// `touched` are the settings the session asked the owner to change.
    static func end(touched: [String]) -> GuidePage {
        let reminder = touched.isEmpty ? "" : "\n\n" + touched.joined(separator: "\n\n")
        return GuidePage(title: "끝", text: "시험이 끝났습니다. 고맙습니다." + reminder, buttons: [.close], clicks: 1...1)
    }
    static let motionReminder = "\"동작 줄이기\"를 시험 전과 같게 돌려놓으셨는지 확인하세요."
    static let voiceReminder = "VoiceOver를 시험 전과 같게 돌려놓으셨는지 확인하세요."

    static let press = GuidePage(
        title: "1단계", text: "트랙패드를 눌러 \"한 번 허용\"을 클릭하세요. 승인 창이 사라집니다.", clicks: 1...1)
    static let tap = GuidePage(
        title: "2단계", text: """
        이번에는 트랙패드를 누르지 말고 가볍게 두드려 "거부"를 클릭하세요. 승인 창이 사라집니다.

        두드려서 클릭하는 기능을 쓰지 않으시면 "건너뛰기"를 누르세요.
        """, buttons: [.skip], clicks: 1...1)
    static let mouse = GuidePage(
        title: "3단계", text: """
        마우스로 "한 번 허용"을 클릭하세요. 승인 창이 사라집니다.

        마우스가 없으면 "건너뛰기"를 누르세요.
        """, buttons: [.skip], clicks: 1...1)
    static let hold = GuidePage(
        title: "4단계", text: """
        "한 번 허용"을 누른 채로 셋까지 세고 손을 떼세요. 손을 뗄 때까지 포인터를 버튼 위에 그대로 두세요.

        승인 창이 남아 있으면 정상입니다.
        """, clicks: 1...1)
    static let field = GuidePage(
        title: "5단계", text: "큰 네모를 짧게 한 번 클릭하세요. 승인 창이 저절로 사라지더라도 그대로 두세요. 결과는 프로그램이 기록합니다.",
        hasField: true, clicks: 0...4)
    static let double = GuidePage(
        title: "6단계", text: """
        큰 네모를 빠르게 두 번 클릭하세요. 모두 세 번 합니다.

        승인 창이 나타나거나 움직여도 남아 있으면 정상입니다. 포인터가 옮겨져도 괜찮습니다.
        """, hasField: true, clicks: 6...6)
    static let warped = GuidePage(
        title: "7단계", text: "큰 네모를 한 번 클릭하세요. 포인터가 갑자기 다른 곳으로 옮겨져도 괜찮습니다.", hasField: true, clicks: 1...1)
    static let display = GuidePage(
        title: "9단계", text: """
        "에이전트 커서"는 에이전트 이름이 표시된 색깔 커서입니다. 직접 움직이는 포인터와는 다릅니다.

        외장 디스플레이가 있으면 케이블을 뽑고 5초 뒤에 다시 연결하세요. 에이전트 커서와 승인 창이 남은 화면으로 옮겨지면 정상입니다. \
        없으면 "건너뛰기"를 누르세요.
        """, buttons: [.skip], clicks: 0...1)
    static let motion = GuidePage(
        title: "10단계", text: """
        시스템 설정 > 손쉬운 사용 > 동작에서 "동작 줄이기"를 켜고 "계속"을 누르세요. 에이전트 커서가 한 번에 이동하면 정상입니다.

        이제 "동작 줄이기"를 끄고 "계속"을 다시 누르세요. 이번에는 에이전트 커서가 미끄러지듯 움직이면 정상입니다.

        "다시"가 보이면 설정이 아직 바뀌지 않은 것입니다. 설정을 확인하고 "계속"을 다시 누르세요. 그래도 그대로이거나 커서가 움직이지 \
        않으면 "건너뛰기"를 누르세요.

        평소에 켜 두셨다면 시험이 끝난 뒤 다시 켜세요. 중간에 그만두실 때도 원래대로 돌려놓으세요.
        """, buttons: [.skip, .goOn], clicks: 2...2)
    static let voice = GuidePage(
        title: "11단계: VoiceOver 켜기", text: """
        화면 오른쪽 위에 승인 창이 열려 있습니다. 클릭하지 말고 그대로 두세요.

        Command와 F5를 함께 눌러 VoiceOver를 켜세요. 노트북 키보드에서는 Fn도 함께 누르세요. 환영 창이 열리면 Return 키를 누르세요. \
        VoiceOver가 켜진 채로 창이 닫힙니다.

        VoiceOver가 켜진 뒤 승인 창의 제목과 응답하는 방법을 읽어 주면 "모두 들렸음"을, 읽어 주지 않으면 "안 들린 것이 있음"을 누르세요. \
        "다시"가 보이면 VoiceOver가 아직 켜지지 않은 것입니다. 켜지지 않으면 "건너뛰기"를 누르세요.

        중간에 그만두실 때도 VoiceOver를 원래대로 돌려놓으세요.
        """, buttons: [.skip, .heard, .notHeard], clicks: 1...1)
    static let listen = GuidePage(
        title: "11단계: 들어 보기", text: """
        곧 화면 오른쪽 위에 승인 창이 열립니다. 열릴 때 제목과 응답하는 방법을 읽어 주는지 들어 보세요.

        승인 창의 제목 위에 포인터를 올리세요. 클릭하지 말고 Fn, Control, Option, Shift, F5를 함께 누르세요. 키보드에 Fn 키가 없거나 \
        기능 키를 Fn 없이 쓰신다면 Fn은 빼고 누르세요. 그다음 Control과 Option을 누른 채로 오른쪽 화살표 키를 누를 때마다 다음 항목으로 넘어갑니다. 모든 항목과 두 버튼의 \
        이름을 읽어 주는지 들어 보세요.

        이제 메뉴 막대의 Polypointer 아이콘을 클릭하세요. 아래쪽 화살표 키로 옮겨 가며 메뉴 항목도 읽어 주는지 들어 보세요. Esc 키를 \
        누르면 메뉴가 닫힙니다.

        Command와 F5를 다시 누르면 VoiceOver가 꺼집니다. 켤 때 Fn을 함께 누르셨다면 이때도 함께 누르세요. 끝으로 "모두 들렸음"이나 \
        "안 들린 것이 있음"을 고르세요.
        """, buttons: [.heard, .notHeard], clicks: 2...2)

    /// Step 8 names the shortcut that is registered.
    static func shortcut(_ keys: String) -> GuidePage {
        GuidePage(
            title: "8단계", text: """
            \(keys)를 함께 누르세요. 모두 세 번 합니다. 세 번째에는 먼저 메뉴 막대의 Polypointer 아이콘을 클릭해 메뉴를 연 다음 누르세요.

            누를 때마다 메뉴 막대 아이콘이 동그라미 안에 네모가 있는 모양으로 바뀌면 정상입니다.

            "응용 프로그램 강제 종료" 창이 열리면 Control이 빠진 것입니다. 그 창을 닫고 다시 누르세요. \
            몇 번 눌러도 아이콘이 바뀌지 않으면 "건너뛰기"를 누르세요.
            """, buttons: [.skip], clicks: 0...1)
    }

    static let shortcutKeys = ["Control, Option, Command, Esc", "Control, Option, Command, Delete", "Control, Shift, Command, Esc"]

    static let clickPages = [start(clicksDuration), press, tap, mouse, hold, field, double, warped, shortcut(shortcutKeys[0])]
    static let screenPages = [start(screenDuration), display, motion, voice, listen]
}

/// Tells the owner one step at a time. It never activates ProbeDriver, and closing it ends the session.
@MainActor
final class GuideWindow: NSObject, NSWindowDelegate {
    let field = FieldView()
    private let panel: NSPanel
    private let title = NSTextField(labelWithString: "")
    private let text = NSTextField(wrappingLabelWithString: "")
    private let again = NSTextField(labelWithString: "다시")
    private let buttons = NSStackView()
    private let stop = NSTextField(labelWithString: "그만두려면 언제든 이 창을 닫으세요.")
    private let onButton: @MainActor (GuideButton) -> Void
    private let onClose: @MainActor () -> Void
    private static let width: CGFloat = 540

    init(onButton: @escaping @MainActor (GuideButton) -> Void, onClose: @escaping @MainActor () -> Void) {
        self.onButton = onButton
        self.onClose = onClose
        panel = ClickField.makePanel(size: CGSize(width: Self.width, height: 300), style: [.titled, .closable, .nonactivatingPanel])
        super.init()
        panel.title = "승인 창 시험 안내"
        panel.delegate = self
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .secondaryLabelColor
        text.font = .systemFont(ofSize: 18)
        text.preferredMaxLayoutWidth = Self.width - 48
        text.isSelectable = false
        again.font = .systemFont(ofSize: 26, weight: .bold)
        again.textColor = .systemOrange
        buttons.spacing = 10
        stop.font = .systemFont(ofSize: 13)
        stop.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [title, text, field, again, buttons, stop])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        stack.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        field.widthAnchor.constraint(equalToConstant: Self.width - 48).isActive = true
        field.heightAnchor.constraint(equalToConstant: 240).isActive = true
        panel.contentView = stack
    }

    var frame: CGRect { panel.frame }

    /// Fills the window without showing it.
    func set(_ page: GuidePage, count: Int? = nil) {
        title.stringValue = count.map { "\(page.title) (\($0)번째)" } ?? page.title
        text.stringValue = page.text
        field.isHidden = !page.hasField
        again.isHidden = true
        for view in buttons.arrangedSubviews { view.removeFromSuperview() }
        for (index, kind) in GuideButton.allCases.enumerated() where page.buttons.contains(kind) {
            let button = NSButton(title: kind.rawValue, target: self, action: #selector(pressed))
            button.tag = index
            button.controlSize = .large
            buttons.addArrangedSubview(button)
        }
        buttons.isHidden = page.buttons.isEmpty
        stop.isHidden = page.buttons.contains(.close)
        fit()
    }

    func show(_ page: GuidePage, count: Int? = nil) {
        set(page, count: count)
        panel.orderFrontRegardless()
    }

    func askAgain(_ isNeeded: Bool) {
        again.isHidden = !isNeeded
        fit()
    }

    func close() {
        panel.delegate = nil
        panel.close()
    }

    /// The upper left corner stays, on the left of the main display and away from the prompts.
    private func fit() {
        guard let content = panel.contentView, let area = NSScreen.screens.first?.visibleFrame else { return }
        content.layoutSubtreeIfNeeded()
        let size = panel.frameRect(forContentRect: CGRect(origin: .zero, size: content.fittingSize)).size
        panel.setFrame(CGRect(x: area.minX + 40, y: area.maxY - 60 - size.height, width: size.width, height: size.height), display: true)
    }

    /// The page as an image, drawn without showing the window.
    func image(_ appearance: NSAppearance.Name) -> CGImage? {
        panel.appearance = NSAppearance(named: appearance)
        guard let content = panel.contentView, let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return nil }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let page = NSImage(size: content.bounds.size)
        page.addRepresentation(bitmap)
        let whole = NSImage(size: page.size, flipped: false) { [panel] area in
            panel.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                area.fill()
            }
            page.draw(in: area)
            return true
        }
        return whole.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    func windowWillClose(_ notification: Notification) { onClose() }

    @objc private func pressed(_ sender: NSButton) { onButton(GuideButton.allCases[sender.tag]) }
}
