import Foundation
import SeatCore

/// What an action did, by what the page shows afterwards.
extension PageAction {
    func arm(
        _ token: String?, _ kind: String, _ expect: Condition?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) {
        let armed = try await read(
            "arm", [token.map { .string($0) } ?? .null, .string(kind), expect.map(BrowserDriver.value) ?? .null], document, permit
        )
        guard armed["problem"] == nil else { throw refused(.staleElement) }
    }

    enum Settled {
        case answer(JSONValue)
        /// The page navigated, which it may have been about to do anyway.
        case pageChanged
        /// The page closed, crashed or does not answer.
        case silent
    }

    /// Waits in the page until `wait` answers, and asks `check` once when the time is over.
    func settled(
        _ wait: String, checking check: String, for time: Duration, _ document: PageDocument,
        _ permit: borrowing ActionPermit, isDone: (JSONValue) -> Bool
    ) async throws(ActionError) -> Settled {
        let id = UUID().uuidString
        do {
            let first = try await page.read(check, in: document, until: limit(permit))
            if isDone(first) { return .answer(first) }
            do {
                return .answer(try await page.read(wait, [.string(id)], in: document, until: min(permit.deadline, clock.now + time)))
            } catch .noAnswer {
                page.cancelWait(id, in: document)
                return .answer(try await page.read(check, in: document, until: limit(permit)))
            }
        } catch {
            return error == .documentGone ? .pageChanged : .silent
        }
    }

    /// `before` is how the expected condition stood right before the event.
    func proof(
        of name: String, _ expect: Condition?, before: String?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        let time = expect == nil ? Self.settleTime : Self.expectTime
        let settled = try await settled("untilProof", checking: "proof", for: time, document, permit) { $0["by"]?.string != nil }
        switch settled {
        case .pageChanged:
            guard let expect else {
                return .unverified(Observation("the \(name) was sent and the page navigated, which can have another cause" + Self.hint))
            }
            guard expect.within == nil else {
                return .unverified(Observation("the page navigated; the element named by 'within' is gone"))
            }
            guard before == "fails", await holds(expect, until: min(permit.deadline, clock.now + time)) else {
                return .unverified(Observation("the page navigated, and the expected condition was not seen to become true"))
            }
            return .verified(Observation("the expected condition holds now and did not before"))
        case .silent:
            return .unverified(Observation("the \(name) was sent, but the page closed or did not answer before it could be checked"))
        case .answer(let report):
            switch report["by"]?.string {
            case "expect": return .verified(Observation("the expected condition holds now and did not before"))
            case "element": return .verified(Observation("the \(name) reached its target and the state of the element changed"))
            case "container": return .verified(Observation("the \(name) reached its target and what belongs to the element changed"))
            case "overlay": return .verified(Observation("the \(name) reached its target and a dialog or menu opened or closed"))
            case "dropTarget": return .verified(Observation("a trusted drop arrived and the element at the drop point changed"))
            case "focus": return .verified(Observation("the key reached the page and the focus or the text cursor moved"))
            case "gone": return .unverified(Observation("the element named by 'within' is gone after the \(name)"))
            default: return .unverified(Observation(Self.missing(name, report)))
            }
        }
    }

    /// Whether the condition comes to hold in the page that is there now, or in one that follows it.
    private func holds(_ condition: Condition, until deadline: Moment) async -> Bool {
        while clock.now < deadline {
            let id = UUID().uuidString
            do {
                let document = try await page.document(until: deadline)
                return try await page.read("untilHolds", [.string(id), BrowserDriver.value(of: condition)], in: document, until: deadline)
                    .string == "holds"
            } catch {
                guard error == .documentGone else { return false }
            }
        }
        return false
    }

    private static let hint = "; name what should appear or vanish with expect to have it checked"

    /// Says what was seen without the text of the condition or of the page.
    private static func missing(_ name: String, _ report: JSONValue) -> String {
        let delivery = if report["arrived"]?.bool == true {
            "the \(name) reached its target, but nothing that belongs to it was seen to change"
        } else if report["elsewhere"]?.bool == true {
            "the \(name) reached another element than its target"
        } else {
            "the page reported no \(name)"
        }
        switch report["condition"]?.string {
        case "holds": return delivery + "; the expected condition held already before"
        case "fails": return delivery + "; the expected condition does not hold"
        case "secure": return delivery + "; the value of a field cannot be checked"
        case "unknown": return delivery + "; the page could not be read completely"
        default: return delivery + hint
        }
    }
}
