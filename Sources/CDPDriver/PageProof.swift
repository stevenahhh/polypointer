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
        /// The page navigated.
        case pageChanged
        /// The page closed, crashed, does not answer, or navigated before the event was seen to arrive.
        case silent
    }

    /// Waits in the page until `wait` answers, and asks `check` once when the time is over.
    func settled(
        _ wait: String, checking check: String, for time: Duration, _ document: PageDocument,
        _ permit: borrowing ActionPermit, isDone: (JSONValue) -> Bool
    ) async throws(ActionError) -> Settled {
        let id = UUID().uuidString
        do {
            // Asked at once as well: a page that navigates soon could not answer later.
            let first = try await page.read(check, in: document, until: limit(permit))
            if isDone(first) { return .answer(first) }
            do {
                return .answer(try await page.read(wait, [.string(id)], in: document, until: min(permit.deadline, clock.now + time)))
            } catch .noAnswer {
                page.cancelWait(id, in: document)
                return .answer(try await page.read(check, in: document, until: limit(permit)))
            } catch .documentGone {
                return first["arrived"]?.bool == true ? .pageChanged : .silent
            }
        } catch {
            return .silent
        }
    }

    func proof(
        of name: String, _ expect: Condition?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        let time = expect == nil ? Self.settleTime : Self.expectTime
        let settled = try await settled("untilProof", checking: "proof", for: time, document, permit) { $0["by"]?.string != nil }
        switch settled {
        case .pageChanged:
            // An element of the old page is gone with it, and that proves nothing.
            if expect?.within != nil { return .unverified(Observation("the page navigated; the element named by 'within' is gone")) }
            return .verified(Observation("the \(name) reached its target and the page navigated"))
        case .silent:
            return .unverified(Observation("the \(name) was sent, but the page navigated, closed or did not answer before it could be checked"))
        case .answer(let report):
            switch report["by"]?.string {
            case "expect": return .verified(Observation("the expected condition holds now and did not before"))
            case "element": return .verified(Observation("the \(name) reached its target and the state of the element changed"))
            case "dropTarget": return .verified(Observation("a trusted drop arrived and the element at the drop point changed"))
            case "focus": return .verified(Observation("the key reached the page and the focus or the text cursor moved"))
            case "page": return .verified(Observation("the \(name) reached its target and the page changed"))
            case "gone": return .unverified(Observation("the element named by 'within' is gone after the \(name)"))
            default: return .unverified(Observation(Self.missing(name, report)))
            }
        }
    }

    /// Says what was seen without the text of the condition or of the page.
    private static func missing(_ name: String, _ report: JSONValue) -> String {
        let delivery = if report["arrived"]?.bool == true {
            "the \(name) reached its target, but no change was seen"
        } else if report["elsewhere"]?.bool == true {
            "the \(name) reached another element than its target"
        } else {
            "the page reported no \(name)"
        }
        switch report["condition"]?.string {
        case "holds": return delivery + "; the expected condition held already before"
        case "fails": return delivery + "; the expected condition does not hold"
        case "secure": return delivery + "; a secure field cannot be checked"
        case "unknown": return delivery + "; the page could not be read completely"
        default: return delivery
        }
    }
}
