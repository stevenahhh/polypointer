import Foundation
import MCP

/// The parts of a JSON-RPC message that tell which answer it asks for, is, or gives up.
struct Envelope: Decodable {
    private enum Key: String, CodingKey { case id, method, params, requestId, result, error }

    /// The id of a message that gets an answer. The SDK takes one with a result or an error for an
    /// answer, even if it also has a method.
    let request: ID?
    /// The id of an answer.
    let answer: ID?
    /// The id of the request that a cancellation gives up.
    let cancelled: ID?

    init(from decoder: any Decoder) throws {
        let fields = try? decoder.container(keyedBy: Key.self)
        let id = try? fields?.decode(ID.self, forKey: .id)
        let method = try? fields?.decode(String.self, forKey: .method)
        let isAnswer = fields.map { $0.contains(.result) || $0.contains(.error) } ?? false
        request = method != nil && !isAnswer ? id : nil
        answer = isAnswer ? id : nil
        let isCancellation = method == CancelledNotification.name && fields?.contains(.id) == false
        let params = isCancellation ? try? fields?.nestedContainer(keyedBy: Key.self, forKey: .params) : nil
        cancelled = try? params?.decode(ID.self, forKey: .requestId)
    }

    var hasLongID: Bool {
        if case .string(let text)? = request { text.utf8.count > BoundedTransport.longestID } else { false }
    }

    static func parts(of message: Data) -> [Envelope] {
        let decoder = JSONDecoder()
        return (try? decoder.decode([Envelope].self, from: message)) ?? (try? decoder.decode(Envelope.self, from: message)).map { [$0] } ?? []
    }

    /// The message without the parts that match; nil when nothing is left.
    static func removing(from message: Data, where matches: (Envelope) -> Bool) -> Data? {
        let parts = parts(of: message)
        guard parts.contains(where: matches) else { return message }
        // Not a batch, so the match is all there is. A batch that cannot be taken apart stays whole.
        guard let values = try? JSONDecoder().decode([Value].self, from: message) else { return parts.count > 1 ? message : nil }
        let kept = zip(values, parts).filter { !matches($1) }.map(\.0)
        return kept.isEmpty ? nil : try? JSONEncoder().encode(kept)
    }
}
