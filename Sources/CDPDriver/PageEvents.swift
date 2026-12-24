import SeatCore

/// How an action talks to the page, and what a failure means for its receipt.
extension PageAction {
    func mouse(
        _ type: String, _ x: Double, _ y: Double, isPressed: Bool = false, holding hold: HeldInput.Hold,
        _ texts: TextsLook, _ permit: borrowing ActionPermit
    ) async throws(ActionError) {
        let isButton = type != "mouseMoved"
        try await event("Input.dispatchMouseEvent", [
            "type": .string(type), "x": .number(x), "y": .number(y), "button": isButton || isPressed ? "left" : "none",
            "buttons": type == "mousePressed" || isPressed ? 1 : 0, "clickCount": isButton ? 1 : 0,
        ], holding: hold, texts, permit)
    }

    /// `texts` is what the look before this event answered, never what the permit asks for.
    func event(
        _ method: String, _ params: JSONValue, holding hold: HeldInput.Hold, _ texts: TextsLook, _ permit: borrowing ActionPermit
    ) async throws(ActionError) {
        let call = try held.post(method, params, holding: hold, by: gesture, texts, permit: permit)
        try await answered(call, permit)
    }

    func answered(_ call: CDPCall, _ permit: borrowing ActionPermit) async throws(ActionError) {
        do {
            _ = try await page.connection.answer(to: call, until: limit(permit))
        } catch {
            throw failure(error)
        }
    }

    func read(
        _ method: String, _ arguments: [JSONValue], _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> JSONValue {
        do {
            return try await page.read(method, arguments, in: document, until: limit(permit))
        } catch {
            throw failure(error)
        }
    }

    func limit(_ permit: borrowing ActionPermit) -> Moment { min(permit.deadline, clock.now + Self.commandTimeout) }

    /// Before the first event nothing happened and the engine may try another way. After it, the
    /// action may have had an effect, whatever went wrong.
    func refused(_ reason: NotDispatchedReason) -> ActionError {
        guard gesture.hasPosted else { return .notDispatched(reason) }
        return .dispatchedUnverified(Observation(
            "the target changed or could not be checked after the first event; the action was not completed"
        ))
    }

    func failure(_ failure: CDPFailure) -> ActionError {
        guard gesture.hasPosted else {
            return .notDispatched(failure == .documentGone || failure == .targetGone ? .staleElement : .unsupported)
        }
        let seen = switch failure {
        case .targetGone: "the page closed or crashed, or its connection ended, during the action"
        case .documentGone: "the page navigated during the action"
        case .noAnswer: "the browser did not answer an event in time"
        case .notSent, .unknownCommand, .invalidParameters, .failed: "the browser refused a command during the action"
        }
        return .dispatchedUnverified(Observation(seen))
    }
}
