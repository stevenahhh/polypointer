import CoreGraphics
import SeatCore

/// The texts of one prompt. Only `rows` hold untrusted text, each value in its own field.
struct PromptContent: Equatable {
    struct Row: Equatable {
        let label: String
        let value: String
        /// The value never takes more lines than this, whatever it contains.
        var maxLines = 1
        /// Something the program says about itself, drawn weaker than what was verified.
        var isClaim = false
        /// Drawn below the value.
        var nearby: AppTexts?
    }

    /// Less than two lines of the value column. Wrapped at words, two neighboring lines are always
    /// fuller than one line, so a path of this width never needs more than three.
    static let pathWidth: CGFloat = 460

    let title: String
    /// Why the prompt appears again; nil when it does not.
    let repeatReason: String?
    let rows: [Row]
    let notes: [String]
    let approve: String
    let deny: String
    let hardwareOnly: String
    /// Only for VoiceOver, whose own press the prompt refuses: any program could send one.
    let voiceOverHelp: String

    /// Read aloud, so it holds no text from apps, pages or agents. That is in the fields.
    var announcement: String { "\(title) \(voiceOverHelp)" }

    @MainActor
    init(_ subject: PromptSubject, names: SeatNames) {
        let text = names.text
        deny = text(.promptDeny)
        hardwareOnly = text(.promptHardwareOnly)
        voiceOverHelp = text(.promptVoiceOver)
        // The agent may have gone to the same button of another item, so this speaks only of the earlier approval.
        repeatReason = if case .action(let request) = subject, request.textsChangedAfterApproval { text(.promptTextsChanged) } else { nil }
        switch subject {
        case .action(let request):
            let window = names.directory.describe(request.window)
            var site: String?
            let titleText: Message
            switch request.reason {
            case .risk: titleText = .promptActionTitle
            case .pointerTakeover: titleText = .promptTakeoverTitle
            case .followLinks(let asked): (titleText, site) = (.promptLinksTitle, asked)
            }
            title = text(titleText)
            // The reason takes three lines below the title. What the approved prompt showed as well takes one
            // line each instead; the title of the window may be new.
            let isRepeated = request.textsChangedAfterApproval
            rows = [
                Row(label: text(.fieldAgent), value: names.seat(request.seat)),
                Row(label: text(.fieldAction), value: text(request.intent.message)),
                Row(
                    label: text(.fieldTarget), value: UntrustedText.clean(request.label) ?? text(.labelUnknown),
                    maxLines: isRepeated ? 1 : 3, nearby: AppTexts(request, text: text)
                ),
                Row(label: text(.fieldApp), value: names.app(window), maxLines: isRepeated ? 1 : 2),
                Row(label: text(.fieldWindow), value: names.title(window), maxLines: 2),
                site.map { Row(label: text(.fieldSite), value: UntrustedText.clean($0) ?? text(.labelUnknown), maxLines: 2) },
            ].compactMap(\.self)
            let reason: Message = switch request.reason {
            case .risk(.risky): .promptRisky
            case .risk(.unclassified), .risk(.safe): .promptUnclassified
            case .pointerTakeover: .promptTakeoverNote
            case .followLinks: .promptLinksNote
            }
            // It says of the effect and of the names what the two other sentences say, only more plainly.
            let notProven = text(request.isUnnamed || UntrustedText.clean(request.label) == nil ? .promptNotProvenUnnamed : .promptNotProven)
            notes = if !request.isNotProven {
                [text(reason), text(.promptNamesNote)]
            } else if reason == .promptUnclassified {
                [notProven]
            } else {
                [text(reason), notProven]
            }
            approve = text(site == nil ? .promptAllowOnce : .promptAllowLinks)
        case .newApp(let app):
            title = text(.promptNewAppTitle)
            let (verified, claimed): (String?, String?) = switch app.signer {
            case .apple(let identifier): (identifier, nil)
            case .team(let identifier, _): (nil, identifier)
            case .unproven: (nil, nil)
            }
            let identifier = UntrustedText.clean(verified).map { Row(label: text(.fieldIdentifier), value: $0, maxLines: 2) }
            let claimedIdentifier = UntrustedText.clean(claimed).map {
                Row(label: text(.fieldClaimedIdentifier), value: $0, maxLines: 2, isClaim: true)
            }
            let path = UntrustedText.cleanPath(app.path, width: Self.pathWidth, font: PromptView.valueFont).map {
                Row(label: text(.fieldLocation), value: $0, maxLines: 3)
            }
            let name = UntrustedText.clean(app.claimedName) ?? text(.appUnknown)
            rows = [
                Row(label: text(.fieldSigner), value: names.signer(app.signer)), identifier, path,
                Row(label: text(.fieldClaimedName), value: name, isClaim: true), claimedIdentifier,
            ].compactMap(\.self)
            notes = [
                text(.promptNewAppSetUp), text(.promptNewAppNote), text(.promptNewAppLasts),
                text(app.signer == .unproven ? .promptNewAppNewBuild : .promptNewAppUpdates),
                text(.promptNewAppCovers), text(.promptNamesNote),
            ]
            approve = text(.promptAllowApp)
        case .resume:
            title = text(.promptResumeTitle)
            rows = []
            notes = [text(.promptResumeNote)]
            approve = text(.promptResume)
        }
    }

    /// Top right of the display, below the menu bar.
    static func frame(size: CGSize, on display: Display) -> CGRect {
        let area = display.visibleFrame.insetBy(dx: 16, dy: 16)
        return CGRect(x: max(area.maxX - size.width, area.minX), y: area.minY, width: size.width, height: size.height)
    }
}

extension IntentKind {
    var message: Message {
        switch self {
        case .click: .actionClick
        case .hover: .actionHover
        case .typeText: .actionTypeText
        case .pressKey: .actionPressKey
        case .scroll: .actionScroll
        case .pointerDrag: .actionPointerDrag
        case .html5Drag: .actionHTML5Drag
        }
    }
}
