import AppKit

/// What the person reads during the steps of seize-gate, one page at a time.
enum SeizePage: String, CaseIterable {
    case intro, highSound, deepSound, longSound, moveCable, pause, moveOther, listened, listenedWithReceiver, listenAgain
    case restBeforeSeize, handsOff, circle, letGo, seizeDone
    case receiverAttached, restBeforeUnplug, unplug, plugIn, allDone

    var title: String {
        switch self {
        case .intro, .highSound, .deepSound, .longSound, .moveCable, .pause, .moveOther, .listened, .listenedWithReceiver,
             .listenAgain:
            "마우스 측정 1단계: 마우스 확인"
        case .restBeforeSeize, .circle, .letGo, .seizeDone: "마우스 측정 2단계: 케이블 마우스"
        case .handsOff: "마우스 측정"
        case .receiverAttached, .restBeforeUnplug, .unplug, .plugIn, .allDone: "마우스 측정 3단계: 케이블 분리"
        }
    }

    var text: String {
        switch self {
        case .intro: """
            전체 측정은 5분 정도 소요됩니다.
            노트북 덮개는 열어 두셔도 되고 닫아 두셔도 됩니다.
            측정이 끝날 때까지 덮개를 열거나 닫지 마십시오.
            외부 모니터와 USB 허브도 연결하거나 분리하지 마십시오.

            1단계는 1분 정도입니다.
            먼저 소리 세 가지를 들려 드립니다.
            아직 마우스를 움직이지 마십시오.
            """
        case .highSound: "높은 소리: 안내받은 동작을 시작합니다."
        case .deepSound: "낮은 소리: 동작을 멈추고 다음 안내를 읽습니다."
        case .longSound: "긴 소리: 단계가 끝났습니다."
        case .moveCable: """
            케이블이 연결된 마우스만 움직이십시오.
            낮은 소리가 날 때까지 8초 동안 계속합니다.
            """
        case .pause: """
            멈추십시오.
            마우스에서 손을 떼십시오.
            """
        case .moveOther: """
            이번에는 케이블이 없는 마우스만 움직이십시오.
            낮은 소리가 날 때까지 8초 동안 계속합니다.
            """
        case .listened: """
            1단계가 끝났습니다.
            케이블 마우스를 먼저 움직이셨는지 알려 주십시오.
            답변을 확인한 뒤 2단계를 시작합니다.
            """
        case .listenedWithReceiver: """
            1단계가 끝났습니다.
            케이블 마우스를 먼저 움직이셨는지 알려 주십시오.

            케이블 마우스의 무선 수신기가 연결되어 있습니다.
            3단계 전에 그 수신기를 뽑아 주십시오.
            다른 마우스의 수신기는 그대로 두십시오.
            """
        case .listenAgain: """
            1단계를 한 번 더 진행합니다.
            케이블이 연결된 마우스를 먼저 움직이십시오.
            케이블이 없는 마우스는 그다음에 움직입니다.
            한 번에 하나만 움직이십시오.
            """
        case .restBeforeSeize: """
            키보드와 트랙패드, 모든 마우스에서 손을 떼십시오.
            1분 정도 그대로 기다립니다.
            건드리시면 1분을 처음부터 다시 셉니다.
            1분이 지나면 이 창이 사라지고 새 창이 나타납니다.
            그동안에도 손을 떼고 계십시오.
            트랙패드는 건드리지 마십시오.
            커서가 움직이면 측정이 실패로 기록됩니다.

            높은 소리가 나면 케이블 마우스만 움직입니다.
            낮은 소리가 나면 모든 마우스에서 손을 떼십시오.
            긴 소리가 나면 2단계가 끝납니다.

            """ + Self.wayOut(keyCost: "키를 누르거나 클릭하면 앱을 새로 빌드하고 이 단계를 반복합니다.")
        case .handsOff: """
            키보드와 트랙패드, 모든 마우스에서 손을 떼십시오.
            높은 소리가 나면 시작합니다.
            이 측정을 요청하지 않으셨다면 아무 키나 누르십시오.

            """ + Self.cutOff
        case .circle: """
            케이블 마우스만 크게 원을 그리며 움직이십시오.
            낮은 소리가 날 때까지 계속합니다.
            화면의 커서는 멈춰 있어야 정상입니다.
            트랙패드는 건드리지 마십시오.
            커서가 움직이면 측정이 실패로 기록됩니다.

            그만두려면 다른 마우스를 움직이십시오.
            그 마우스가 작동하지 않으면 아무 키나 누르십시오.
            """ + "\n" + Self.cutOff
        case .letGo: """
            멈추십시오.
            키보드와 트랙패드, 모든 마우스에서 손을 떼십시오.
            긴 소리가 날 때까지 기다립니다.

            """ + Self.cutOff
        case .seizeDone: """
            2단계가 끝났습니다.
            이 창이 사라지면 마우스를 쓰셔도 됩니다.
            """
        case .receiverAttached: """
            아직 3단계를 시작할 수 없습니다.
            케이블 마우스의 무선 수신기가 연결되어 있습니다.
            케이블을 뽑아도 마우스가 무선으로 계속 작동합니다.
            그 수신기를 뽑은 뒤 알려 주십시오.
            다른 마우스의 수신기는 그대로 두십시오.
            """
        case .restBeforeUnplug: """
            키보드와 트랙패드, 모든 마우스에서 손을 떼십시오.
            1분 정도 그대로 기다립니다.
            건드리시면 1분을 처음부터 다시 셉니다.
            1분이 지나면 이 창이 사라지고 새 창이 나타납니다.
            그동안에도 손을 떼고 계십시오.

            높은 소리가 나면 케이블 마우스를 뒤집어 놓으십시오.
            그다음 컴퓨터에서 마우스 케이블을 뽑습니다.
            낮은 소리가 나면 같은 포트에 케이블을 다시 연결합니다.
            긴 소리가 나면 모든 측정이 끝납니다.

            """ + Self.wayOut(keyCost: "키를 누르거나 클릭하면 이 단계를 한 번 더 진행합니다.")
        case .unplug: """
            먼저 케이블 마우스를 뒤집어 놓으십시오.
            그다음 컴퓨터에서 마우스 케이블을 뽑습니다.
            마우스 케이블만 뽑고 허브나 모니터의 케이블은 그대로 두십시오.
            다른 마우스는 건드리지 마십시오.

            """ + Self.cutOff
        case .plugIn: """
            마우스는 뒤집힌 그대로 두십시오.
            같은 포트에 케이블을 다시 연결합니다.
            손을 떼고 긴 소리를 기다리십시오.

            """ + Self.cutOff
        case .allDone: """
            모든 측정이 끝났습니다. 고맙습니다.
            이 창이 사라지면 마우스를 쓰셔도 됩니다.
            """
        }
    }

    private static let cutOff = "긴 소리 없이 창이 사라지면 측정이 중단된 것입니다."

    private static func wayOut(keyCost: String) -> String { """

        측정 중에 그만두려면 다른 마우스를 움직이십시오.
        케이블 마우스가 다시 작동하고 이 단계는 나중에 반복합니다.
        그래도 작동하지 않으면 아무 키나 누르십시오.
        \(keyCost)
        케이블 마우스가 4분 넘게 멈춰 있으면 케이블을 뽑으십시오.
        그다음 케이블을 다시 연결합니다.
        """
    }
}

/// Shows a page on every display. It takes no click, never activates ProbeDriver and says nothing about input.
@MainActor
final class SeizeGuide {
    private static let width: CGFloat = 680
    private var panels: [NSPanel] = []

    func show(_ page: SeizePage) {
        _ = NSApplication.shared
        let old = panels
        panels = NSScreen.screens.map { screen in
            let content = Self.content(page)
            let panel = NSPanel(
                contentRect: CGRect(origin: .zero, size: content.fittingSize), styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: false)
            panel.contentView = content
            panel.level = .statusBar
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let area = screen.visibleFrame, size = panel.frame.size
            panel.setFrameOrigin(CGPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
            panel.orderFrontRegardless()
            return panel
        }
        for panel in old { panel.close() }
    }

    /// Whether the window server shows the page on every display, and the screen is on and unlocked. A window
    /// of another program can still lie above it.
    var isOnScreen: Bool {
        guard !panels.isEmpty, !ScreenLock.isOn, CGDisplayIsAsleep(CGMainDisplayID()) == 0,
              let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        let shown = listed.filter { ($0[kCGWindowAlpha as String] as? Double ?? 0) >= 1 }
            .compactMap { $0[kCGWindowNumber as String] as? Int }
        return Set(panels.map(\.windowNumber)).isSubset(of: shown)
    }

    /// Gives the window server a moment to show the page.
    func appears() async -> Bool {
        for _ in 0..<20 {
            if isOnScreen { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return isOnScreen
    }

    /// Writes every page as an image and shows no window.
    static func draw(in directory: String) -> Bool {
        SeizePage.allCases.enumerated().allSatisfy { index, page in
            let view = content(page)
            view.appearance = NSAppearance(named: index.isMultiple(of: 2) ? .aqua : .darkAqua)
            view.frame = CGRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let name = String(format: "%02d-%@.png", index + 1, page.rawValue)
            let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
            return bitmap.representation(using: .png, properties: [:]).map { Run.create($0, at: url.path) } ?? false
        }
    }

    private static func content(_ page: SeizePage) -> NSView {
        let title = NSTextField(labelWithString: page.title)
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.textColor = .secondaryLabelColor
        let text = NSTextField(wrappingLabelWithString: page.text)
        text.font = .systemFont(ofSize: 24, weight: .medium)
        text.textColor = .labelColor
        text.isSelectable = false
        text.preferredMaxLayoutWidth = width - 72
        let stack = NSStackView(views: [title, text])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 36, bottom: 32, right: 36)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let card = Card()
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: width),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        return card
    }
}

private final class Card: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.controlAccentColor.setFill()
        bounds.frame(withWidth: 4)
    }
}
