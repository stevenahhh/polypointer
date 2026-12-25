import ApplicationServices
import SeatCore
import SystemKit

/// Everything of an element that an agent can see. The value of a secure text field is never in it.
struct NodeContent: Hashable, Sendable {
    /// `AXSecureTextField` for a secure text field.
    let role: String
    /// As the app told it, nil when it told none or it was not read.
    let subrole: String?
    var label: String?
    let identifier: String?
    var value: AXContent?
    let isEnabled: Bool
    let isSelected: Bool?
    let isExpanded: Bool?
    /// What is not known. It is neither the same as anything nor different from it.
    var unread: Set<AXPart>
    /// The name or identifier that the app answers with kAXErrorFailure: the same as itself and as nothing else. See `AXAttributes`.
    var unanswered: Set<AXPart>

    init(_ attributes: AXAttributes, value: AXContent?) {
        role = attributes.isSecure ? kAXSecureTextFieldSubrole : attributes.role
        subrole = attributes.subrole
        label = attributes.label
        identifier = attributes.identifier
        self.value = value
        isEnabled = attributes.isEnabled
        isSelected = attributes.isSelected
        isExpanded = attributes.isExpanded
        unread = attributes.unread
        unanswered = attributes.unanswered
    }

    /// A value that the element did not tell is unknown. Throws when the element or the app is gone.
    init(_ attributes: AXAttributes, _ value: Result<AXContent?, AXCallFailure>) throws(AXCallFailure) {
        var attributes = attributes
        var content: AXContent?
        switch value {
        case .success(let found): content = found
        case .failure(let error):
            guard ![.cannotComplete, .permissionMissing, .invalidElement].contains(error) else { throw error }
            attributes.unread.insert(.value)
        }
        self.init(attributes, value: content)
    }

    var isSecure: Bool { role == kAXSecureTextFieldSubrole }

    /// A reference names an element only as long as this is known to stay the same.
    func isSameThing(as other: NodeContent) -> Bool { unmatched(by: other) == nil }

    /// The first part that keeps this from being known as the same thing as `other`: one that is unread on either side, or one that
    /// differs. Its name only.
    func unmatched(by other: NodeContent) -> EventTrail.Part? {
        let unread = unread.union(other.unread)
        if unread.contains(.label) { return .unreadLabel }
        if unread.contains(.identifier) { return .unreadIdentifier }
        if role != other.role { return .roleDiffers }
        if label != other.label || unanswered.contains(.label) != other.unanswered.contains(.label) { return .labelDiffers }
        if identifier != other.identifier || unanswered.contains(.identifier) != other.unanswered.contains(.identifier) { return .identifierDiffers }
        return nil
    }

    /// Whether something that is known on both sides differs.
    func differs(from other: NodeContent) -> Bool {
        // A name that the app does not answer is no more known than one that could not be read: it proves no effect.
        let unread = unread.union(other.unread).union(unanswered).union(other.unanswered)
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
                let (content, frame, inside) = try calls.describe(element, limit: limits.childrenPerElement)
                nodes.append(Node(element: element, parent: parent, depth: depth, content: content, frame: frame))
                guard let (children, isAll) = try inside?.get() else { continue }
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
    /// With `describe(_:limit:)` the only place that reads the value of an element for its content.
    func describe(_ element: AXElement) throws(AXCallFailure) -> (content: NodeContent, frame: CGRect?) {
        let attributes = try attributes(of: element)
        return (try content(of: element, attributes), attributes.frame)
    }

    private func content(of element: AXElement, _ attributes: AXAttributes) throws(AXCallFailure) -> NodeContent {
        guard !attributes.isSecure else { return NodeContent(attributes, value: nil) }
        return try NodeContent(attributes, Result { () throws(AXCallFailure) in try value(of: element) })
    }

    /// The same with the children. Nil for a secure text field, whose parts would tell the length of its value.
    func describe(
        _ element: AXElement, limit: Int
    ) throws(AXCallFailure) -> (content: NodeContent, frame: CGRect?, children: AXChildren?) {
        let (attributes, children) = try attributesAndChildren(of: element, limit: limit)
        return (try content(of: element, attributes), attributes.frame, children)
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
