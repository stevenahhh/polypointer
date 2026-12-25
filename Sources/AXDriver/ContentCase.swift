import ApplicationServices
import SystemKit

/// What `ProbeDriver ax-live` looks at to find what stops the driver on a real window. Nothing here is used by the app.
@_spi(ContentCase) public enum ContentCase {
    /// What an app reports for an unread part of an element, and where the driver made it unread. Names only.
    public struct Origin: Sendable, Equatable {
        public let part: String
        public let place: String
        /// "unread" refuses, "unanswered" is the state of an app that answers kAXErrorFailure as it does every time.
        public let state: String

        public init(part: String, place: String, state: String = "unread") { (self.part, self.place, self.state) = (part, place, state) }
    }

    /// The attributes that the driver asks of every element with one question, and the children.
    public static let attributeNames = LiveAccessibilityCalls.names + [kAXChildrenAttribute]

    /// Where each unread part of the element is made unread. Nil when the app could not be asked.
    public static func origins(of element: AXUIElement) -> [Origin]? {
        let calls = LiveAccessibilityCalls(), asked = AXElement(element)
        guard let found = try? calls.answers(of: asked, with: []).found else { return nil }
        let value = Result { () throws(AXCallFailure) in try calls.value(of: asked) }
        return try? calls.unreadOrigins(found: found, value: value)
    }
}

extension LiveAccessibilityCalls {
    /// The unread parts of an element given the answers of an app, in the order in which the driver makes them: the multiple read, the
    /// naming of an element without a title, the value, and a text that changes by itself.
    func unreadOrigins(
        found: [String: AnyObject], value: Result<AXContent?, AXCallFailure>
    ) throws(AXCallFailure) -> [ContentCase.Origin] {
        var origins: [ContentCase.Origin] = []
        var known: [String: Set<AXPart>] = [:]
        func add(_ parts: Set<AXPart>, _ place: String, _ state: String) {
            for part in parts.subtracting(known[state] ?? []).sorted(by: { "\($0)" < "\($1)" }) {
                origins.append(ContentCase.Origin(part: "\(part)", place: place, state: state))
            }
            known[state, default: []].formUnion(parts)
        }
        let read = try Self.attributes(from: found)
        add(read.unread, "attributes(from:)", "unread")
        add(read.unanswered, "attributes(from:)", "unanswered")
        let labelled = try labelled(read, from: found)
        add(labelled.unread, "labelled", "unread")
        add(labelled.unanswered, "labelled", "unanswered")
        let content = try NodeContent(labelled, value)
        add(content.unread, "value read", "unread")
        add(content.asProof().unread, "PassingText.asProof", "unread")
        return origins
    }
}
