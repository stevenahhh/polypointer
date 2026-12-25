/// The screen cases of the overlay that a program can run. The numbers are those of the final list in the
/// evidence of the overlay screen cases.
enum OverlayCase: String, CaseIterable {
    /// 3w is case 3, on both buttons, with clicks that name the window of the prompt and the point in it.
    case plainClick = "2", forgedClick = "3", forgedInWindow = "3w", forgedAfterMove = "4a", forgedWhileTyping = "4b", keysAndPress = "5"
    case typing = "8", shortcut = "10a", menuStop = "10c", secureField = "10s", fourSeats = "12", clickAtCursor = "13", fullScreen = "14", displayLink = "16"
    /// The last one ends the overlay that the others use.
    case lateRelease = "19", heldPrograms = "22", shortcutTaken = "11"

    var trials: Int {
        switch self {
        case .plainClick: 40
        case .forgedAfterMove, .forgedWhileTyping: PostWay.allCases.count * 5
        case .forgedClick, .typing: 20
        case .forgedInWindow: 10
        case .keysAndPress: 8
        case .menuStop: 6
        case .secureField: SecureInput.trialsPerRun
        case .shortcut: 2 * StopSituation.allCases.map(\.trials).reduce(0, +)
        case .clickAtCursor: 4
        case .fullScreen, .displayLink, .lateRelease: 2
        case .shortcutTaken, .fourSeats, .heldPrograms: 1
        }
    }

    static func parse(_ list: String) -> [OverlayCase]? {
        let names = list.split(separator: ",").map(String.init)
        let cases = allCases.filter { names.contains($0.rawValue) }
        guard !cases.isEmpty, cases.count == names.count, cases.map(\.trials).reduce(0, +) <= 50 else { return nil }
        if cases.contains(.secureField), cases.count > 1 { return nil }
        return cases
    }
}

/// Where the stop shortcut is pressed in case 10a. The own menu and its submenu come last, so that it is known by then whether the
/// shortcut arrives by a way at all.
enum StopSituation: String, CaseIterable {
    case otherApp = "other app", prompt, otherMenu = "menu of another app", twice = "two presses", draggedPrompt = "prompt dragged"
    case ownMenu = "menu", ownSubmenu = "submenu"

    var trials: Int {
        switch self {
        case .otherApp, .prompt: 1
        case .otherMenu, .twice, .draggedPrompt, .ownMenu, .ownSubmenu: 3
        }
    }

    var needsPrompt: Bool { self == .prompt || self == .draggedPrompt }
    var isOwnMenu: Bool { self == .ownMenu || self == .ownSubmenu }
}

/// The trials of one situation. One whose menu does not come to rest is made again, three times at most.
struct RestTries {
    var left: Int
    private(set) var more = 3
    private(set) var atRest = 0

    init(left: Int) { self.left = left }

    mutating func count(_ wasAtRest: Bool?) {
        if wasAtRest == true { atRest += 1 }
        if wasAtRest == false, more > 0 { more -= 1 } else { left -= 1 }
    }
}

/// How far the case got with opening the submenu.
enum SubmenuStep: String {
    case menuClosed = "the menu did not open", noItem = "the item was not found", covered = "the window at the item is not of ProbeDriver"
    case notOpened = "clicked, but no second menu window appeared"
    case notSeen = "clicked, and a second menu window is there, but the submenu did not report that it opened", open = "open"

    /// After the click. The window server shows a second window of a menu whether or not the submenu reported it.
    init(isOpen: Bool, ownMenuWindows: Int) { self = isOpen ? .open : ownMenuWindows > 1 ? .notSeen : .notOpened }
}
