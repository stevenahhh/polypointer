import ApplicationServices
import AppKit
@_spi(ContentCase) import AXDriver

/// Every element of the windows A and B of ProbeTarget by raw accessibility: role, subrole, place in the tree, each attribute that the driver
/// asks for by the single and the multiple call where it is not an ordinary value, the answers of the title element, and which parts are
/// unread and where the driver makes them so. No text of an app is in it, only the names and numbers of answers.
enum AXLiveElements {
    static let limit = 250, depth = 12

    /// The roles of all elements of both windows.
    @MainActor
    static func roles(_ pid: pid_t) async -> Set<String> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInteractive).async { continuation.resume(returning: Set(walk(pid).map(\.role))) }
        }
    }

    @MainActor
    static func dump(_ pid: pid_t) async -> [[String: Any]] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInteractive).async { continuation.resume(returning: walk(pid).map(row)) }
        }
    }

    private struct Entry {
        let window: String
        let index: Int
        let depth: Int
        let path: String
        let element: AXUIElement
        let role: String
    }

    private nonisolated static func walk(_ pid: pid_t) -> [Entry] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var found: [Entry] = []
        for window in LiveFocusHands.elements(app, kAXWindowsAttribute).found {
            AXUIElementSetMessagingTimeout(window, 0.5)
            guard let title = LiveFocusHands.string(window, kAXTitleAttribute), ["A", "B"].contains(title) else { continue }
            var pending: [(element: AXUIElement, depth: Int, path: String)] = [(window, 0, "")]
            var next = 0
            while next < pending.count, pending.count < limit {
                let (element, level, above) = pending[next]
                next += 1
                AXUIElementSetMessagingTimeout(element, 0.5)
                let role = LiveFocusHands.string(element, kAXRoleAttribute) ?? "no role"
                let path = above.isEmpty ? role : "\(above)/\(role)"
                found.append(Entry(window: title, index: next - 1, depth: level, path: path, element: element, role: role))
                guard level < depth else { continue }
                pending += LiveFocusHands.elements(element, kAXChildrenAttribute).found.map { ($0, level + 1, path) }
            }
        }
        return found
    }

    private nonisolated static func row(_ entry: Entry) -> [String: Any] {
        let element = entry.element
        let answers = AXLiveWindows.Answers(element)
        let origins = ContentCase.origins(of: element)
        var row: [String: Any] = [
            "window": entry.window, "i": entry.index, "depth": entry.depth, "role": entry.role, "path": entry.path,
            "subrole": LiveFocusHands.string(element, kAXSubroleAttribute) ?? "none",
            "notOrdinary": answers.rows.filter { !$0.hasSuffix("single=value multiple=value") },
            "unread": origins.map { $0.map { "\($0.part) \($0.state) @ \($0.place)" } } ?? ["the app did not answer"],
        ]
        var titleElement: CFTypeRef?
        let asked = AXUIElementCopyAttributeValue(element, kAXTitleUIElementAttribute as CFString, &titleElement)
        if asked == .success, let titleElement, CFGetTypeID(titleElement) == AXUIElementGetTypeID() {
            let own = titleElement as! AXUIElement
            AXUIElementSetMessagingTimeout(own, 0.5)
            row["titleElement"] = [kAXRoleAttribute, kAXTitleAttribute, kAXValueAttribute].map { name -> String in
                var value: CFTypeRef?
                return "\(name) \(AXLiveWindows.Answers.kind(AXUIElementCopyAttributeValue(own, name as CFString, &value), value))"
            }
        }
        return row
    }
}
