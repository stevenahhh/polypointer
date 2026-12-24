import CoreGraphics
import SeatCore

public struct WindowDescription: Equatable, Sendable {
    public let appName: String?
    public let title: String?
    /// Points, origin at the top left of the primary display.
    public let frame: CGRect

    public init(appName: String?, title: String?, frame: CGRect) {
        self.appName = appName
        self.title = title
        self.frame = frame
    }
}

/// What the app knows about seats and windows. The overlay calls it on the main actor while it
/// draws, so every method answers from memory and never waits. All text is untrusted.
@MainActor
public protocol SeatDirectory: AnyObject {
    /// The agent's name, or nil for a numbered default.
    func name(of seat: SeatID) -> String?
    /// Nil when the window no longer exists.
    func describe(_ window: WindowRef) -> WindowDescription?
    /// Where an element is inside its window, or nil when unknown.
    func location(of element: ElementRef, in window: WindowRef) -> WindowPoint?
    /// The windows as the person sees them now. Unlike the rest this asks the window server.
    func windowsInView() -> WindowStack
}

extension SeatDirectory {
    public func windowsInView() -> WindowStack { .current() }
}

/// Texts for seats and windows, shared by the cursors, the menu and the prompt.
@MainActor
struct SeatNames {
    static let maxSeatNameLength = 24
    private static let restInset: CGFloat = 12

    let directory: any SeatDirectory
    let text: Localizer

    func seat(_ id: SeatID) -> String { chosenName(of: id) ?? text(.seatDefaultName, String(id.slot + 1)) }

    /// At the cursor: the number that a prompt calls the agent, then the name it has. What is cut is the name.
    func cursor(_ id: SeatID) -> String {
        chosenName(of: id).map { "\(id.slot + 1) \(UntrustedText.isolated($0))" } ?? seat(id)
    }

    private func chosenName(of id: SeatID) -> String? {
        UntrustedText.clean(directory.name(of: id), maxLength: Self.maxSeatNameLength)
    }

    /// The seat's number as the subject of a sentence. A name that somebody else chose never stands in a title.
    func subject(_ id: SeatID) -> String {
        let number = id.slot + 1, name = text(.seatDefaultName, String(number))
        // The Korean particle follows the sound of the last digit.
        return text.language == "ko" ? name + ([2, 4, 5, 9].contains(number % 10) ? "가" : "이") : name
    }

    func app(_ window: WindowDescription?) -> String {
        UntrustedText.clean(window?.appName) ?? text(.appUnknown)
    }

    func title(_ window: WindowDescription?) -> String {
        guard let window else { return text(.windowUnknown) }
        return UntrustedText.clean(window.title) ?? text(.windowUntitled)
    }

    func signer(_ signer: ProgramSigner) -> String {
        switch signer {
        case .apple: text(.signerApple)
        // Apple gives a team ten letters and digits. Anything else would be a text in a place for words of ours.
        case .team(_, let team) where (1...10).contains(team.count) && team.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }:
            text(.signerTeam, UntrustedText.isolated(team))
        case .team: text(.signerUnproven)
        case .unproven: text(.signerUnproven)
        }
    }

    /// A menu grows with its widest item, so names in it are cut.
    func menuSeat(_ id: SeatID) -> String { UntrustedText.fit(seat(id), width: 200) }

    /// App and window title on one line of a menu.
    func menuPlace(_ window: WindowDescription?) -> String {
        guard let window else { return text(.windowUnknown) }
        let app = UntrustedText.fit(app(window), width: 140)
        let title = UntrustedText.fit(title(window), width: 240)
        return text(.windowPlace, UntrustedText.isolated(app), UntrustedText.isolated(title))
    }

    /// Where a seat's cursor belongs: its target, else the top trailing corner of its window, out of the
    /// way. Agents supply points, so a point outside the window is moved onto its edge.
    func spot(of seat: SeatBoard.Seat) -> CGPoint? {
        guard let window = seat.lease, let frame = directory.describe(window)?.frame else { return nil }
        let point: WindowPoint? = switch seat.target {
        case .point(let point): point
        case .element(let element): directory.location(of: element, in: window)
        case nil: nil
        }
        guard let point, point.x.isFinite, point.y.isFinite else {
            return CGPoint(x: max(frame.maxX - Self.restInset, frame.minX), y: min(frame.minY + Self.restInset, frame.maxY))
        }
        return CGPoint(
            x: frame.minX + min(max(point.x, 0), frame.width), y: frame.minY + min(max(point.y, 0), frame.height)
        )
    }
}
