import Foundation

/// Every user-facing text. The raw value is the key in both `Localizable.strings` files.
enum Message: String, CaseIterable, Sendable {
    case statusUnknown = "status.unknown"
    case statusRunning = "status.running"
    case statusStopped = "status.stopped"
    case statusStoppedSleep = "status.stopped.sleep"
    case statusStoppedLocked = "status.stopped.locked"
    case statusStoppedOtherUser = "status.stopped.otherUser"
    case menuStopAll = "menu.stopAll"
    case menuResume = "menu.resume"
    case menuPermissions = "menu.permissions"
    case menuHeld = "menu.held"
    case menuHeldChosen = "menu.held.chosen"
    case menuHeldMore = "menu.held.more"
    case menuNoSeats = "menu.noSeats"
    case hotKeyAlternate = "hotKey.alternate"
    case hotKeyUnavailable = "hotKey.unavailable"
    case seatDefaultName = "seat.defaultName"
    case seatNoWindow = "seat.noWindow"
    case seatDetail = "seat.detail"
    case seatCursor = "seat.cursor"
    case windowPlace = "window.place"
    case windowUnknown = "window.unknown"
    case windowUntitled = "window.untitled"
    case appUnknown = "app.unknown"
    case stuckTitle = "stuck.title"
    case stuckDetail = "stuck.detail"
    case activityIdle = "activity.idle"
    case activityApproval = "activity.approval"
    case activityClick = "activity.click"
    case activityHover = "activity.hover"
    case activityTypeText = "activity.typeText"
    case activityPressKey = "activity.pressKey"
    case activityScroll = "activity.scroll"
    case activityDrag = "activity.drag"
    case outcomeDone = "outcome.done"
    case outcomeUncertain = "outcome.uncertain"
    case outcomeRefused = "outcome.refused"
    case outcomeDenied = "outcome.denied"
    case outcomeStopped = "outcome.stopped"
    case promptClickTitle = "prompt.title.click"
    case promptHoverTitle = "prompt.title.hover"
    case promptTypeTextTitle = "prompt.title.typeText"
    case promptPressKeyTitle = "prompt.title.pressKey"
    case promptScrollTitle = "prompt.title.scroll"
    case promptPointerDragTitle = "prompt.title.pointerDrag"
    case promptHTML5DragTitle = "prompt.title.html5Drag"
    case targetUnnamed = "target.unnamed"
    case placeApp = "place.app"
    case placeWindow = "place.window"
    case promptQuoteNote = "prompt.quoteNote"
    case promptCancel = "prompt.cancel"
    case promptNewAppReach = "prompt.newApp.reach"
    case promptNewAppMore = "prompt.newApp.more"
    case promptNewAppTitle = "prompt.newApp.title"
    case promptResumeTitle = "prompt.resume.title"
    case promptRisky = "prompt.risky"
    case promptUnclassified = "prompt.unclassified"
    case promptTakeoverNote = "prompt.takeover.note"
    case promptTextsChanged = "prompt.textsChanged"
    case promptNewAppSetUp = "prompt.newApp.setUp"
    case promptNewAppNote = "prompt.newApp.note"
    case promptNewAppBehind = "prompt.newApp.behind"
    case promptNewAppLasts = "prompt.newApp.lasts"
    case promptNewAppUpdates = "prompt.newApp.updates"
    case promptNewAppNewBuild = "prompt.newApp.newBuild"
    case promptNewAppCovers = "prompt.newApp.covers"
    case signerApple = "signer.apple"
    case signerTeam = "signer.team"
    case signerUnproven = "signer.unproven"
    case promptResumeNote = "prompt.resume.note"
    case promptNamesNote = "prompt.namesNote"
    case promptHardwareOnly = "prompt.hardwareOnly"
    case promptVoiceOver = "prompt.voiceOver"
    case promptAllowOnce = "prompt.allowOnce"
    case promptAllowApp = "prompt.allowApp"
    case promptResume = "prompt.resume"
    case promptDeny = "prompt.deny"
    case fieldSigner = "field.signer"
    case fieldClaimedIdentifier = "field.claimedIdentifier"
    case fieldClaimedName = "field.claimedName"
    case fieldIdentifier = "field.identifier"
    case fieldLocation = "field.location"
    case nearbyLabel = "nearby.label"
    case nearbyDragLabel = "nearby.label.drag"
    case nearbyNone = "nearby.none"
    case nearbyUnknown = "nearby.unknown"
    case nearbyUnreadable = "nearby.unreadable"
    case nearbySpoken = "nearby.spoken"
    case permissionTitle = "permission.title"
    case permissionIntro = "permission.intro"
    case permissionAccessibility = "permission.accessibility"
    case permissionAccessibilityUse = "permission.accessibility.use"
    case permissionScreenRecording = "permission.screenRecording"
    case permissionScreenRecordingUse = "permission.screenRecording.use"
    case permissionInputMonitoring = "permission.inputMonitoring"
    case permissionInputMonitoringUse = "permission.inputMonitoring.use"
    case permissionGranted = "permission.granted"
    case permissionMissing = "permission.missing"
    case permissionRequest = "permission.request"
    case permissionRequestLabel = "permission.request.label"
}

/// Looks texts up in the human's preferred language. It picks the language itself because a
/// resource bundle otherwise follows the localizations of the app that contains it.
struct Localizer: Sendable {
    let language: String
    private let bundle: Bundle

    init(preferences: [String] = Locale.preferredLanguages) {
        language = Bundle.preferredLocalizations(from: ["en", "ko"], forPreferences: preferences).first ?? "en"
        guard let path = Bundle.module.path(forResource: language, ofType: "lproj"), let bundle = Bundle(path: path) else {
            preconditionFailure("OverlayUI is missing its \(language) texts")
        }
        self.bundle = bundle
    }

    func callAsFunction(_ message: Message, _ arguments: String...) -> String {
        let format = bundle.localizedString(forKey: message.rawValue, value: nil, table: nil)
        return arguments.isEmpty ? format : String(format: format, arguments: arguments)
    }
}
