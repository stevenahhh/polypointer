import AppKit
import SeatCore

/// The texts of one prompt. Only `box` holds texts of others.
struct PromptContent: Equatable {
    /// Who signed an app that wants to connect, as the system has checked it.
    struct Signer: Equatable {
        let label: String
        let value: String
    }

    struct Reason: Equatable {
        let text: String
        /// Drawn with the caution symbol.
        var isCaution = false
    }

    /// At the usual text size, like every width here.
    static let innerWidth: CGFloat = 360

    private let text: Localizer
    let styles: TextStyles
    /// Only words of ours, because it is read aloud too.
    let title: String
    /// Whose cursor stands beside the title.
    private(set) var slot: Int?
    /// Right below the title. Why the prompt appears again comes first.
    private(set) var reasons: [Reason] = []
    private(set) var signer: Signer?
    private(set) var box: AppBox?
    /// Right below the box, if there is one.
    private(set) var note: String?
    /// That the app has more texts than the box. One of them can be the one that matters, so this has a line of its own.
    private(set) var leftOut: String?
    /// What the box does not say, because the app gives nothing for it or nobody can read it.
    private(set) var gaps: [String] = []
    /// The one thing the answer depends on.
    private(set) var lead: String?
    /// What the person has to know before answering.
    private(set) var lines: [String] = []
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

    /// `hasStopShortcut` is false when no key combination stops the agents. The person learns it where they decide that
    /// agents may act, since the icon in the menu bar can be hidden.
    @MainActor
    init(_ subject: PromptSubject, names: SeatNames, styles: TextStyles = TextStyles(), hasStopShortcut: Bool = true) {
        let text = names.text, width = Self.innerWidth * styles.unit
        (self.text, self.styles) = (text, styles)
        hint = text(.promptHint)
        refusal = text(.promptRefused)
        voiceOverHelp = text(.promptVoiceOver)
        buttonHelp = text(.promptButtonHelp)
        more = text(.promptNewAppMore)
        switch subject {
        case .action(let request):
            title = text(request.title, names.subject(request.seat))
            slot = request.seat.slot
            let window = names.directory.describe(request.window)
            let box = AppBox(Self.fields(request, window), width: width, styles: styles, text: text)
            self.box = box
            reasons = Self.reasons(request, isNameMissing: !box.gaps.isDisjoint(with: [.fieldTarget, .fieldAlso])).map {
                Reason(text: text($0), isCaution: $0 == .promptRisky)
            }
            leftOut = Self.leftOut(request.surroundings, text)
            gaps = Self.gaps(request, window, box.gaps).map { text($0) }
            (deny, approve) = (text(.promptDeny), text(.promptAllowOnce))
        case .newApp(let app):
            title = text(.promptNewAppTitle)
            signer = Signer(label: text(.fieldSigner), value: names.signer(app.signer))
            let box = AppBox(Self.fields(app), width: width, styles: styles, text: text)
            self.box = box
            if box.gaps.contains(.fieldClaimedName) { gaps = [text(.gapClaimedName)] }
            lead = text(.promptNewAppSetUp)
            lines = [text(.promptNewAppBehind), text(.promptNewAppReach), text(.promptNewAppLasts)]
            details = [
                text(.promptNewAppNote), text(app.signer == .unproven ? .promptNewAppNewBuild : .promptNewAppUpdates),
                text(.promptNewAppCovers),
            ]
            (deny, approve) = (text(.promptDeny), text(.promptAllowApp))
        case .resume(let cause):
            title = text(.promptResumeTitle)
            let reason = MenuModel.reason(cause)
            // Who stopped them knows why.
            if reason != .statusStoppedByPerson { reasons = [Reason(text: text(reason))] }
            note = text(.promptResumeNote)
            (deny, approve) = (text(.promptCancel), text(.promptResume))
        case .pausedApp(let app):
            title = text(.promptPausedTitle)
            reasons = [Reason(text: text(.promptPausedNote))]
            box = AppBox([.init(label: .fieldApp, raws: [app.label])], width: width, styles: styles, text: text)
            (deny, approve) = (text(.promptCancel), text(.promptAllowAgain))
        }
        if !hasStopShortcut, subject.kind != .action { lines.append(text(.promptNoStopShortcut, text(.menuStopAll))) }
        if box?.rows.isEmpty == false { note = text(.promptBoxNote) }
        announcement = "\(title) \(text(.promptNeedsClick))"
    }

    func waiting(_ count: Int) -> String {
        count == 1 ? text(.promptWaitingOne) : text(.promptWaitingMore, String(count))
    }

    /// Why the prompt appears again, what the action does, and how sure it is what the target is.
    private static func reasons(_ request: ConfirmationRequest, isNameMissing: Bool) -> [Message] {
        // The agent may have gone to the same button of another item, so this speaks only of the earlier approval.
        var reasons: [Message] = request.textsChangedAfterApproval ? [.promptTextsChanged] : []
        var isEffectUnknown = request.isNotProven
        switch request.reason {
        case .risk(.risky): reasons.append(.promptRisky)
        case .risk(.unclassified), .risk(.safe): isEffectUnknown = true
        case .pointerTakeover: reasons.append(.promptTakeoverNote)
        }
        let isUnnamed = isNameMissing && request.names.isEmpty
        // Of a target that is not proven even the name can be wrong, if it has one. One sentence says both. The key that
        // stands in the box for a target without a name is none.
        let isNameInDoubt = request.isNotProven && !isUnnamed && !request.isUnnamed
        if isEffectUnknown { reasons.append(isNameInDoubt ? .promptNotProven : .promptUnclassified) }
        if isNameMissing { reasons.append(isUnnamed ? .targetUnnamed : .targetOneUnnamed) }
        return reasons
    }

    /// The target first, then what tells which one it is.
    private static func fields(_ request: ConfirmationRequest, _ window: WindowDescription?) -> [AppBox.Field] {
        let isDrag = request.intent == .pointerDrag || request.intent == .html5Drag, isOne = request.names.isEmpty
        // Of several controls each has a line of its own, so none is hidden behind the cut of another.
        let targets: [AppBox.Field] = isOne ? [.init(label: .fieldTarget, style: .target, raws: [request.label])] : [
            .init(label: .fieldTarget, style: .control, raws: Array(request.names.prefix(1))),
            .init(label: .fieldAlso, style: .control, raws: Array(request.names.dropFirst())),
        ]
        let nearby: Message = isDrag ? .fieldDragEnds : isOne ? .fieldNearby : .fieldNearbySeveral, around = request.surroundings
        return targets + [
            .init(label: nearby, style: .nearby, raws: (around.texts ?? []).map(withOpenEnd), hiddenValues: around.hiddenValues),
            .init(label: .fieldApp, raws: [window?.appName]), .init(label: .fieldWindow, style: .window, raws: [window?.title]),
        ]
    }

    /// `Surroundings` cuts a long text without a mark. The last word can be a part of another one then, and a number
    /// before it a part of an amount, so both go and the text says that it goes on.
    private static func withOpenEnd(_ text: String) -> String {
        guard text.unicodeScalars.count >= Surroundings.maxLength else { return text }
        var words = text.split(separator: " ")
        repeat { words.removeLast() } while words.last?.contains(where: \.isNumber) == true
        return (words.isEmpty ? text : words.joined(separator: " ")) + "\u{2026}"
    }

    private static func fields(_ app: ConnectingApp) -> [AppBox.Field] {
        let identifier: [AppBox.Field] = switch app.signer {
        case .apple(let identifier): [.init(label: .fieldIdentifier, style: .identifier, raws: [identifier])]
        case .team(let identifier, _): [.init(label: .fieldClaimedIdentifier, style: .identifier, raws: [identifier])]
        case .unproven: []
        }
        return [.init(label: .fieldClaimedName, raws: [app.claimedName])] + identifier
            + [.init(label: .fieldLocation, style: .path, raws: app.path.map { [$0] } ?? [])]
    }

    private static func gaps(_ request: ConfirmationRequest, _ window: WindowDescription?, _ unread: Set<Message>) -> [Message] {
        var gaps: [Message] = switch request.surroundings.texts?.isEmpty {
        case nil: [.nearbyUnknown]
        case true?: request.surroundings.leftOut == 0 ? [.nearbyNone] : []
        case false?: unread.isDisjoint(with: [.fieldNearby, .fieldNearbySeveral, .fieldDragEnds]) ? [] : [.nearbyUnreadable]
        }
        guard window != nil else { return gaps + [.gapWindow] }
        if unread.contains(.fieldApp) { gaps.append(.gapApp) }
        if unread.contains(.fieldWindow) { gaps.append(.gapTitle) }
        return gaps
    }

    private static func leftOut(_ surroundings: Surroundings, _ text: Localizer) -> String? {
        guard let texts = surroundings.texts, surroundings.leftOut > 0 else { return nil }
        // Those farther away count too when the box has none, and nobody may have counted them all.
        if texts.isEmpty { return text(.nearbyLeftOut) }
        return surroundings.leftOut == 1 ? text(.nearbyMoreOne) : text(.nearbyMore, String(surroundings.leftOut))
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

private extension ConfirmationRequest {
    var title: Message {
        switch intent {
        case .click: reason == .pointerTakeover ? .promptPointerClickTitle : .promptClickTitle
        case .hover: .promptHoverTitle
        case .typeText: .promptTypeTextTitle
        case .pressKey: .promptPressKeyTitle
        case .scroll: .promptScrollTitle
        // Only the one in the agent browser. With the person's pointer nothing is dragged, so nobody is asked.
        case .pointerDrag, .html5Drag: .promptDragTitle
        }
    }
}
