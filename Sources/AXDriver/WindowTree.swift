import ApplicationServices
import SeatCore
import SystemKit

/// Everything of an element that an agent can see. The value of a secure text field is never in it.
struct NodeContent: Hashable, Sendable {
    /// `AXSecureTextField` for a secure text field.
    let role: String
    let label: String?
    let identifier: String?
    let value: AXContent?
    let isEnabled: Bool
    let isSelected: Bool?
    let isExpanded: Bool?
    /// What is not known. It is neither the same as anything nor different from it.
    let unread: Set<AXPart>

    init(_ attributes: AXAttributes, value: AXContent?) {
        role = attributes.isSecure ? kAXSecureTextFieldSubrole : attributes.role
        label = attributes.label
        identifier = attributes.identifier
        self.value = value
        isEnabled = attributes.isEnabled
        isSelected = attributes.isSelected
        isExpanded = attributes.isExpanded
        unread = attributes.unread
    }

    var isSecure: Bool { role == kAXSecureTextFieldSubrole }

    /// A reference names an element only as long as this is known to stay the same.
    func isSameThing(as other: NodeContent) -> Bool {
        unread.union(other.unread).isDisjoint(with: [.label, .identifier])
            && role == other.role && label == other.label && identifier == other.identifier
    }

    /// Whether something that is known on both sides differs.
    func differs(from other: NodeContent) -> Bool {
        let unread = unread.union(other.unread)
        func differs<Value: Equatable>(_ part: AXPart, _ path: KeyPath<NodeContent, Value>) -> Bool {
            !unread.contains(part) && self[keyPath: path] != other[keyPath: path]
        }
        return role != other.role || differs(.label, \.label) || differs(.identifier, \.identifier) || differs(.value, \.value)
            || differs(.isEnabled, \.isEnabled) || differs(.isSelected, \.isSelected) || differs(.isExpanded, \.isExpanded)
    }
}

extension [NodeContent] {
    func differs(from other: [NodeContent]) -> Bool {
        count != other.count || zip(self, other).contains { $0.differs(from: $1) }
    }
}

struct Node: Sendable {
    let element: AXElement
    /// Index of the parent, which always comes earlier in the tree.
    let parent: Int?
    let depth: Int
    let content: NodeContent
    let frame: CGRect?
    /// False when it has children that are not in the tree.
    var isWhole = true
}

/// The elements below one element, level by level, so that a limit cuts off the depths and not
/// everything after the first long list.
struct WindowTree: Sendable {
    struct Limits: Sendable {
        var elements = 1500
        var depth = 64
        var childrenPerElement = 300
    }

    enum End: Sendable {
        case complete
        /// Cut off by a limit, at the same place each time.
        case size
        /// An element did not say what it is, so two trees may differ although nothing changed.
        case unreadable
        case time
    }

    private(set) var nodes: [Node] = []
    private(set) var end = End.complete

    /// Throws when the root cannot be read or the app stops answering. Another element that cannot
    /// be read is left out, and the tree is then not complete.
    init(
        below root: AXElement, calls: any AccessibilityCalls, limits: Limits = Limits(),
        until deadline: Moment, clock: any EngineClock
    ) throws(AXCallFailure) {
        var pending: [(element: AXElement, parent: Int?, depth: Int)] = [(root, nil, 0)]
        var seen: Set<AXElement> = [root]
        var next = 0
        while next < pending.count {
            guard clock.now < deadline else {
                end = .time
                for entry in pending[next...] { if let parent = entry.parent { nodes[parent].isWhole = false } }
                return
            }
            let (element, parent, depth) = pending[next]
            next += 1
            do {
                let (content, frame) = try calls.describe(element)
                nodes.append(Node(element: element, parent: parent, depth: depth, content: content, frame: frame))
                // The parts of a secure text field would tell the length of its value.
                if content.isSecure { continue }
                let (children, isAll) = try calls.children(of: element, limit: limits.childrenPerElement)
                if !isAll { cut(at: nodes.count - 1) }
                for child in children where !seen.contains(child) {
                    guard pending.count < limits.elements, depth < limits.depth else {
                        cut(at: nodes.count - 1)
                        break
                    }
                    seen.insert(child)
                    pending.append((child, nodes.count - 1, depth + 1))
                }
            } catch {
                guard let parent, error != .cannotComplete, error != .permissionMissing else { throw error }
                end = .unreadable
                if nodes[nodes.count - 1].element == element { nodes[nodes.count - 1].isWhole = false } else { nodes[parent].isWhole = false }
            }
        }
    }

    private mutating func cut(at index: Int) {
        nodes[index].isWhole = false
        if end == .complete { end = .size }
    }

    /// Nil when a difference to another tree would not mean that the window changed.
    var comparableContents: [NodeContent]? { end == .complete || end == .size ? contents : nil }

    var contents: [NodeContent] { nodes.map(\.content) }

    var childIndices: [[Int]] {
        var children = [[Int]](repeating: [], count: nodes.count)
        for (index, node) in nodes.enumerated() { if let parent = node.parent { children[parent].append(index) } }
        return children
    }

    /// Indices in reading order: every element before its children, and siblings in their order.
    var readingOrder: [Int] {
        let children = childIndices
        var order: [Int] = []
        var stack = nodes.isEmpty ? [] : [0]
        while let index = stack.popLast() {
            order.append(index)
            stack.append(contentsOf: children[index].reversed())
        }
        return order
    }

    /// The elements from the root down to `index`.
    func path(to index: Int) -> [AXElement] {
        var path: [AXElement] = []
        var next: Int? = index
        while let index = next {
            path.append(nodes[index].element)
            next = nodes[index].parent
        }
        return path.reversed()
    }
}

extension AccessibilityCalls {
    /// The only place that reads the value of an element for its content.
    func describe(_ element: AXElement) throws(AXCallFailure) -> (content: NodeContent, frame: CGRect?) {
        var attributes = try attributes(of: element)
        var content: AXContent?
        do {
            if !attributes.isSecure { content = try value(of: element) }
        } catch {
            guard ![.cannotComplete, .permissionMissing, .invalidElement].contains(error) else { throw error }
            attributes.unread.insert(.value)
        }
        return (NodeContent(attributes, value: content), attributes.frame)
    }

    func attributesUnlessGone(of element: AXElement) throws(AXCallFailure) -> AXAttributes? {
        do {
            return try attributes(of: element)
        } catch {
            guard error == .invalidElement else { throw error }
            return nil
        }
    }
}

extension AXContent {
    /// A number without a fraction, such as the state of a checkbox, is written without one.
    var string: String {
        switch self {
        case .text(let text): text
        case .number(let number): Int(exactly: number).map(String.init) ?? String(number)
        }
    }
}
