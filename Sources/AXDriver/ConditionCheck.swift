import Foundation
import SeatCore

/// What one look at the window says about a condition, by the rules of `Condition`.
enum Judgement: Hashable, Sendable {
    case holds, fails
    /// The look did not show everything, so the text may be in the rest.
    case unknown
    /// Only a secure text field could decide it.
    case secure
}

extension Condition {
    /// `tree` starts at the element named by `within`, or at the window.
    func judge(_ tree: WindowTree) -> Judgement {
        if within != nil {
            let contents = tree.contents
            let hidesValues = contents.contains(where: \.isSecure)
            if hidesValues, contents.allSatisfy({ $0.isSecure || $0.value == nil }) { return .secure }
        }
        let text = text.precomposedStringWithCanonicalMapping
        let isPresent = tree.nodes.contains { node in
            [node.content.label, node.content.value?.string].contains { $0.map { $0.containsScalars(of: text) } ?? false }
        }
        let isAllRead = tree.end == .complete && tree.contents.allSatisfy { $0.unread.union($0.unanswered).isDisjoint(with: [.label, .value]) }
        switch kind {
        case .textPresent: return isPresent ? .holds : isAllRead ? .fails : .unknown
        case .textAbsent: return isPresent ? .fails : isAllRead ? .holds : .unknown
        }
    }
}

extension String {
    /// `text` is in normalization form C already. `contains` would compare whole characters instead.
    fileprivate func containsScalars(of text: String) -> Bool {
        (precomposedStringWithCanonicalMapping as NSString).range(of: text, options: .literal).location != NSNotFound
    }

    /// Equal scalar by scalar in normalization form C, because an app may store text normalized.
    func isSameText(as other: String) -> Bool {
        precomposedStringWithCanonicalMapping.unicodeScalars
            .elementsEqual(other.precomposedStringWithCanonicalMapping.unicodeScalars)
    }
}
