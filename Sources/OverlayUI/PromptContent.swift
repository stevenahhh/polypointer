import AppKit
import SeatCore

/// The texts of one prompt. Only `targets`, `nearby`, `place` and `rows` hold texts of others, each marked as such.
struct PromptContent: Equatable {
    /// One fact about an app that wants to connect.
    struct Row: Equatable {
        let label: String
        let value: String
        /// The value never takes more lines than this, whatever it contains.
        var maxLines = 1
        /// Something the app says about itself, drawn weaker than what was verified.
        var isClaim = false
    }

    struct Reason: Equatable {
        let text: String
        /// Drawn with the caution symbol.
        var isCaution = false
    }

    /// At the usual text size, like every width here.
    static let innerWidth: CGFloat = 360
    /// Less than two lines of the value column. Wrapped at words, two neighboring lines are always
    /// fuller than one line, so a path of this width never needs more than three.
    static let pathWidth: CGFloat = 460

    @MainActor static func targetFont(_ styles: TextStyles, isOne: Bool) -> NSFont { styles.font(isOne ? .title2 : .title3, .semibold) }
    @MainActor static func valueFont(_ styles: TextStyles) -> NSFont { styles.font(.body, .medium) }

    private let text: Localizer
    let styles: TextStyles
    /// Only words of ours, because it is read aloud too.
    let title: String
    /// Whose cursor stands beside the title.
    private(set) var slot: Int?
    /// Right below the title. Why the prompt appears again comes first.
    private(set) var reasons: [Reason] = []
    /// What the action is aimed at and, below `also`, whatever else the same press sets off.
    private(set) var targets: [AppText] = []
    let also: String
    private(set) var nearby: AppTexts?
    private(set) var place: AppText?
    private(set) var rows: [Row] = []
    /// The one thing the answer depends on.
    private(set) var lead: String?
    /// What the person has to know before answering.
    private(set) var lines: [String] = []
    private(set) var note: String?
    /// Opened by a press on `more`.
    private(set) var details: [String] = []
    let more: String
    let hint: String
    let refusal: String
    let approve: String
    let deny: String
    let announcement: String
    /// How to answer with VoiceOver, whose own press does not count: any program could send one.
    let voiceOverHelp: String
    let buttonHelp: String

    @MainActor
    init(_ subject: PromptSubject, names: SeatNames, styles: TextStyles = TextStyles()) {
        let text = names.text, width = Self.innerWidth * styles.unit
        (self.text, self.styles) = (text, styles)
        hint = text(.promptHint)
        refusal = text(.promptRefused)
        voiceOverHelp = text(.promptVoiceOver)
        buttonHelp = text(.promptButtonHelp)
        more = text(.promptNewAppMore)
        also = text(.targetAlso)
        switch subject {
        case .action(let request):
            title = text(request.intent.title, names.subject(request.seat))
            slot = request.seat.slot
            let reason = switch request.reason {
            case .risk(.risky): Reason(text: text(.promptRisky), isCaution: true)
            case .risk(.unclassified), .risk(.safe): Reason(text: text(.promptUnclassified))
            case .pointerTakeover: Reason(text: text(.promptTakeoverNote))
            }
            // The agent may have gone to the same button of another item, so this speaks only of the earlier approval.
            reasons = (request.textsChangedAfterApproval ? [Reason(text: text(.promptTextsChanged))] : []) + [reason]
            if request.names.isEmpty {
                let font = Self.targetFont(styles, isOne: true)
                targets = [AppText(request.label, missing: .targetUnnamed, width: width, lines: 2, font: font, text: text)]
            } else {
                // Each has a line of its own, so none is hidden behind the cut of another.
                let font = Self.targetFont(styles, isOne: false)
                targets = request.names.map { AppText($0, missing: .nearbyUnreadable, width: width, font: font, text: text) }
            }
            let nearby = AppTexts(request, styles: styles, width: width, text: text)
            let place = AppText(names.directory.describe(request.window), width: width, font: styles.font(.callout), text: text)
            (self.nearby, self.place) = (nearby, place)
            note = targets.contains(where: \.isQuote) || place.isQuote || !nearby.lines.isEmpty ? text(.promptQuoteNote) : nil
            (deny, approve) = (text(.promptDeny), text(.promptAllowOnce))
        case .newApp(let app):
            title = text(.promptNewAppTitle)
            rows = Self.rows(app, names: names, styles: styles)
            lead = text(.promptNewAppSetUp)
            lines = [text(.promptNewAppBehind), text(.promptNewAppReach), text(.promptNewAppLasts)]
            details = [
                text(.promptNewAppNote), text(app.signer == .unproven ? .promptNewAppNewBuild : .promptNewAppUpdates),
                text(.promptNewAppCovers), text(.promptNamesNote),
            ]
            (deny, approve) = (text(.promptDeny), text(.promptAllowApp))
        case .resume:
            title = text(.promptResumeTitle)
            note = text(.promptResumeNote)
            (deny, approve) = (text(.promptCancel), text(.promptResume))
        }
        announcement = "\(title) \(text(.promptNeedsClick))"
    }

    func waiting(_ count: Int) -> String {
        count == 1 ? text(.promptWaitingOne) : text(.promptWaitingMore, String(count))
    }

    @MainActor
    private static func rows(_ app: ConnectingApp, names: SeatNames, styles: TextStyles) -> [Row] {
        let text = names.text
        let (verified, claimed): (String?, String?) = switch app.signer {
        case .apple(let identifier): (identifier, nil)
        case .team(let identifier, _): (nil, identifier)
        case .unproven: (nil, nil)
        }
        let identifier = UntrustedText.clean(verified).map { Row(label: text(.fieldIdentifier), value: $0, maxLines: 2) }
        let claimedIdentifier = UntrustedText.clean(claimed).map {
            Row(label: text(.fieldClaimedIdentifier), value: $0, maxLines: 2, isClaim: true)
        }
        let path = UntrustedText.cleanPath(app.path, width: pathWidth * styles.unit, font: valueFont(styles)).map {
            Row(label: text(.fieldLocation), value: $0, maxLines: 3)
        }
        let name = UntrustedText.clean(app.claimedName) ?? text(.appUnknown)
        return [
            Row(label: text(.fieldSigner), value: names.signer(app.signer)), identifier, path,
            Row(label: text(.fieldClaimedName), value: name, isClaim: true), claimedIdentifier,
        ].compactMap(\.self)
    }

    /// Top right of the display, below the menu bar.
    static func frame(size: CGSize, on display: Display) -> CGRect {
        let area = display.promptArea
        return CGRect(x: max(area.maxX - size.width, area.minX), y: area.minY, width: size.width, height: size.height)
    }
}

extension Display {
    var promptArea: CGRect { visibleFrame.insetBy(dx: 16, dy: 16) }
}

extension IntentKind {
    var title: Message {
        switch self {
        case .click: .promptClickTitle
        case .hover: .promptHoverTitle
        case .typeText: .promptTypeTextTitle
        case .pressKey: .promptPressKeyTitle
        case .scroll: .promptScrollTitle
        case .pointerDrag: .promptPointerDragTitle
        case .html5Drag: .promptHTML5DragTitle
        }
    }
}
