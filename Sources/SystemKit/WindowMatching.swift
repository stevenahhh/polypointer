import CoreGraphics
import SeatCore

public enum WindowMatch<Found: Sendable>: Sendable {
    case notFound
    case one(Found)
    /// More than one window fits. The caller must refuse, never pick.
    case ambiguous
    /// A window moved, or changed otherwise, while the two sides were compared. Ask again.
    case changed

    func map<Other>(_ transform: (Found) throws -> Other) rethrows -> WindowMatch<Other> {
        switch self {
        case .notFound: .notFound
        case .one(let found): .one(try transform(found))
        case .ambiguous: .ambiguous
        case .changed: .changed
        }
    }
}

extension WindowMatch: Equatable where Found: Equatable {}

/// The windows of one process, read through accessibility.
struct AXWindows: Equatable, Sendable {
    /// Nil when the app answers that it has none.
    let focused: AXWindow?
    let all: [AXWindow]
}

/// Pairs accessibility windows with window server windows by process, frame and title. Public
/// APIs offer no shared identifier.
enum WindowMatching {
    /// A difference below one point is rounding.
    private static let tolerance: CGFloat = 1

    /// Unique in both directions: `candidate` fits exactly one listed window, and no other
    /// accessibility window of the process fits that one.
    static func window(
        for candidate: AXWindow, among all: [AXWindow], pid: Int32, in listed: [WindowInfo]
    ) -> WindowMatch<WindowRef> {
        let found = single(listed.filter { $0.window.pid == pid && fits(candidate, $0) })
        guard case .one(let info) = found else { return found.map(\.window) }
        let isShared = all.contains { $0.element != candidate.element && fits($0, info) }
        return isShared ? .ambiguous : .one(info.window)
    }

    static func accessibilityWindow(
        for window: WindowRef, among candidates: [AXWindow], in listed: [WindowInfo]
    ) -> WindowMatch<AXWindow> {
        guard let info = listed.first(where: { $0.window == window }) else { return .notFound }
        let found = single(candidates.filter { fits($0, info) })
        guard case .one(let candidate) = found else { return found }
        let back = self.window(for: candidate, among: candidates, pid: window.pid, in: listed)
        return back == .one(window) ? found : .ambiguous
    }

    private static func single<T: Sendable>(_ found: [T]) -> WindowMatch<T> {
        switch found.count {
        case 0: .notFound
        case 1: .one(found[0])
        default: .ambiguous
        }
    }

    /// A missing or empty title is unknown and fits any title, which can only add ambiguity.
    private static func fits(_ candidate: AXWindow, _ info: WindowInfo) -> Bool {
        let a = candidate.frame, b = info.frame
        guard abs(a.minX - b.minX) < tolerance, abs(a.minY - b.minY) < tolerance,
              abs(a.width - b.width) < tolerance, abs(a.height - b.height) < tolerance
        else { return false }
        guard let left = candidate.title, let right = info.title, !left.isEmpty, !right.isEmpty else { return true }
        return left == right
    }
}
