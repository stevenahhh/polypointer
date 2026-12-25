import SeatCore
import SystemKit
import Synchronization

/// What the classifier was last told about a target, and so what an approval is for.
struct Told: Hashable, Sendable {
    let surroundings: Surroundings
    /// Of the texts of its `Section`. Nil when not all of them were read.
    let section: Surroundings?
    /// What the prompt shows, without and with the values of fields.
    let shown: [Surroundings]
    let isInWebContent: Bool?
}

/// The element a reference named when it was last observed.
struct Referenced: Sendable {
    /// From the window down to the element. Accessibility references compare by identity, so another
    /// element that looks the same is a different one.
    let path: [AXElement]
    let content: NodeContent
    let fingerprint: Fingerprint
    let told: Told?

    var window: AXElement { path[0] }
    var element: AXElement { path[path.count - 1] }
}

/// The references of the latest observation of each window. An observation keeps the reference of an
/// element that is unchanged and in the same place with the same fingerprint, and ends every other one.
final class References: Sendable {
    /// More than there can be leases. The window observed longest ago is forgotten first.
    private static let keptWindows = 8

    private struct Observed {
        let tree: WindowTree
        let tokens: [String]
        let indices: [String: Int]
    }

    private struct State {
        var windows: [(window: WindowRef, observed: Observed)] = []
        var issued: UInt64 = 0
        var told: [String: Told] = [:]
    }

    private let state = Mutex(State())

    struct Issued: Sendable {
        let ref: ElementRef
        /// False when nothing tells the element from another one.
        let isDistinct: Bool
    }

    /// Returns one reference for each node of the tree.
    func record(_ tree: WindowTree, of window: WindowRef) -> [Issued] {
        state.withLock { state in
            let earlier = state.windows.first { $0.window == window }?.observed
            let known = Dictionary(uniqueKeysWithValues: (earlier?.tree.nodes ?? []).enumerated().map { ($1.element, $0) })
            let outline = TreeOutline(tree)
            let fingerprints = tree.nodes.indices.map(outline.fingerprint)
            let earlierOutline = earlier.map { TreeOutline($0.tree) }
            func hasSameFingerprint(_ before: Int, _ index: Int) -> Bool {
                fingerprints[index].certainty != .unread && fingerprints[index] == earlierOutline?.fingerprint(of: before)
            }
            var samePlace: [Int?] = []
            var tokens: [String] = []
            for (index, node) in tree.nodes.enumerated() {
                var before = known[node.element]
                if let found = before, let earlier {
                    let parent = earlier.tree.nodes[found].parent
                    if parent != node.parent.flatMap({ samePlace[$0] }) || (parent == nil) != (node.parent == nil) { before = nil }
                }
                samePlace.append(before)
                if let before, let earlier, earlier.tree.nodes[before].content.isSameThing(as: node.content),
                   hasSameFingerprint(before, index) {
                    tokens.append(earlier.tokens[before])
                } else {
                    state.issued += 1
                    tokens.append(MenuReference.prefix(for: node.content) + String(state.issued))
                }
            }
            let indices = Dictionary(uniqueKeysWithValues: tokens.enumerated().map { ($1, $0) })
            state.windows.removeAll { $0.window == window }
            state.windows.append((window, Observed(tree: tree, tokens: tokens, indices: indices)))
            if state.windows.count > Self.keptWindows { state.windows.removeFirst() }
            state.told = state.told.filter { told in state.windows.contains { $0.observed.indices[told.key] != nil } }
            return zip(tokens, fingerprints).map { Issued(ref: ElementRef(token: $0), isDistinct: $1.certainty != .indistinct) }
        }
    }

    func find(_ reference: ElementRef, in window: WindowRef) -> Referenced? {
        let (observed, told) = state.withLock { state in
            (state.windows.first { $0.window == window }?.observed, state.told[reference.token])
        }
        guard let observed, let index = observed.indices[reference.token] else { return nil }
        return Referenced(
            path: observed.tree.path(to: index), content: observed.tree.nodes[index].content,
            fingerprint: TreeOutline(observed.tree).fingerprint(of: index), told: told)
    }

    func tell(_ told: Told, about reference: ElementRef) {
        state.withLock { $0.told[reference.token] = told }
    }

    /// Nil when the latest observation did not show the element.
    func reference(to element: AXElement, in window: WindowRef) -> ElementRef? {
        state.withLock { state in
            guard let observed = state.windows.first(where: { $0.window == window })?.observed,
                  let index = observed.tree.nodes.firstIndex(where: { $0.element == element })
            else { return nil }
            return ElementRef(token: observed.tokens[index])
        }
    }
}

/// Pressing such an element opens a menu that takes the keyboard while it is open. The reference
/// itself says so, because `offer` must know it without a lock and without asking the app. A made-up
/// reference gains nothing: it names no element.
enum MenuReference {
    private static let menu = "menu"

    static func prefix(for content: NodeContent) -> String { opensMenu(content) ? menu : "e" }

    static func opensMenu(_ content: NodeContent) -> Bool { ["AXPopUpButton", "AXMenuButton"].contains(content.role) }

    static func opensMenu(_ reference: ElementRef) -> Bool { reference.token.hasPrefix(menu) }
}
