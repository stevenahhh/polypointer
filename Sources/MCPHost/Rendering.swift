import Foundation
import MCP
import SeatCore
import SeatEngine

extension ActionReceipt {
    var succeeded: Bool {
        switch outcome {
        case .done, .uncertain: true
        case .refused, .denied, .deniedBefore, .stopped: false
        }
    }

    /// Everything the engine knows about the action, without weakening any of it.
    var fields: [String: Value] {
        var fields: [String: Value] = ["action": .string(intent.rawValue)]
        switch outcome {
        case .done(let seen):
            fields["outcome"] = "done"
            fields["observed"] = .string(seen.summary)
        case .uncertain(let seen):
            fields["outcome"] = "uncertain"
            fields["observed"] = .string(seen.summary)
            fields["may_have_taken_effect"] = true
        case .refused(let refusal):
            fields["outcome"] = "refused"
            // The engine leaves out the proximity when it refused because it does not know where
            // the person is. That is not the same as knowing that the person is in the window.
            let focusUnknown = refusal == .wouldDivertHumanInput && proximity == nil
            fields["reason"] = .string(focusUnknown ? StopCause.humanFocusUnknown.toolName : refusal.toolName)
        case .denied(let reason), .deniedBefore(let reason):
            fields["outcome"] = "denied"
            fields["reason"] = .string(reason.toolName)
            if case .deniedBefore = outcome { fields["person_asked"] = false }
        case .stopped(let cause, let eventsPosted):
            fields["outcome"] = "stopped"
            fields["reason"] = .string(cause.toolName)
            fields["events_posted"] = .int(eventsPosted)
            fields["may_have_taken_effect"] = .bool(eventsPosted > 0)
        }
        if let backend { fields["route"] = .string(backend.rawValue) }
        if let guardReport { fields["person_disturbed"] = guardReport.toolValue }
        if !unreleased.isEmpty { fields["unreleased_input"] = unreleased.toolValue }
        return fields
    }
}

extension Set<BackendKind> {
    var toolValue: Value { .array(map(\.rawValue).sorted().map { .string($0) }) }
}

private extension HumanGuard.Report {
    var toolValue: Value {
        switch self {
        case .clean: ["state": "no"]
        case .restored: ["state": "restored"]
        case .violated(let disturbances):
            ["state": "yes", "what": .array(disturbances.map(\.toolName).sorted().map { .string($0) })]
        }
    }
}

private extension Disturbance {
    var toolName: String {
        switch self {
        case .keyWindow: "key_window"
        case .activation: "activation"
        case .windowOrder: "window_order"
        case .systemCursor: "system_cursor"
        }
    }
}

private extension Refusal {
    var toolName: String {
        switch self {
        case .humanPresent: "human_present"
        case .wouldDivertHumanInput: "would_divert_human_input"
        case .needsPointerTakeover: "needs_pointer_takeover"
        case .noBackend: "no_backend"
        case .busy: "busy"
        case .permissionMissing: "permission_missing"
        case .staleElement: "stale_element"
        case .tabBar: "tab_bar"
        case .ambiguousWindow: "ambiguous_window"
        case .indistinctElement: "indistinct_element"
        case .otherControl: "other_control"
        case .leaseLost: "lease_lost"
        case .tabNotSelected: ToolProblem.tabNotSelected.code
        case .approvalVoid: "approval_void"
        case .surroundingsUnknown: "surroundings_unknown"
        case .textsNotCompared: "texts_not_compared"
        case .commandGoesElsewhere: "command_goes_elsewhere"
        case .ignoresBackgroundClicks: "ignores_background_clicks"
        case .clicksDisturbedPerson: "clicks_disturbed_person"
        case .lookTooOld: "look_too_old"
        case .windowTooLarge: "window_too_large"
        case .noAnswer: "app_not_responding"
        }
    }
}

private extension ConfirmationReason {
    var toolName: String {
        switch self {
        case .risk(.risky): "risky_action"
        case .risk(.safe), .risk(.unclassified): "unclassified_action"
        case .pointerTakeover: "pointer_takeover"
        case .followLinks: "follow_links"
        }
    }
}

private extension StopCause {
    var toolName: String {
        switch self {
        case .humanStop: "stopped_by_person"
        case .macSlept: "mac_went_to_sleep"
        case .screenLocked: "screen_locked"
        case .otherUser: "other_user_active"
        case .screenLockUnknown: "screen_lock_unknown"
        case .notResponding: "polypointer_not_responding"
        case .humanTookFocus: "person_took_focus"
        case .humanFocusUnknown: "person_focus_unknown"
        case .seatClosed: "seat_closed"
        // The same word for both: an agent must not learn that a window is hidden from it.
        case .windowClosed, .leaseDenied: "window_gone"
        case .cancelled: "cancelled"
        }
    }
}

extension ToolProblem {
    static let noLease = ToolProblem(code: "lease_lost", message: "You hold no window, or lost it during the call. Use window_lease first.")
    static let timedOut = ToolProblem(code: "timed_out", message: "The app being read did not answer in time.")
    static let cancelled = ToolProblem(code: "cancelled", message: "The call was cancelled.")

    /// What a tool that reads the Mac answers while agents are stopped, and nothing else.
    static func stopped(_ cause: StopCause) -> ToolProblem {
        ToolProblem(
            code: "stopped",
            message: "All agents are stopped, so nothing is read from the Mac. The person decides when agents go on. Do not ask again at once: ask again later, or tell the person what you need.",
            reason: cause.toolName
        )
    }
    /// The same after the person let agents go on again.
    static let stoppedMeanwhile = ToolProblem(
        code: "stopped",
        message: "All agents were stopped during this call, so nothing was done and what it read was dropped. The person has let agents go on since then: call it again if you still need it."
    )
    static let windowGone = ToolProblem(code: "window_gone", message: "windows_list has no such window. Call it again.")

    static let tabNotSelected = ToolProblem(
        code: "tab_not_selected",
        message: "This window is a tab that is not selected, so the person does not see it and nothing can be read or done in it. You cannot select it, and trying again does not help until the person selects the tab or moves it into a window of its own. You keep the window."
    )

    static let windowOnOtherSpace = ToolProblem(
        code: "window_on_other_space",
        message: "This window is on a Space that has not been on screen since Polypointer started, so nothing can be read or done in it yet. You cannot show it. The person has to show it once, by going to its Space. After that it can be used while the person is on another Space too. You keep the window."
    )

    static let noElements = ToolProblem(
        code: "no_elements",
        message: "Polypointer cannot read the elements of this window, so observe can only return a picture: set include_image."
    )

    /// The engine refuses windows of denied apps too. `SeatSession` hides them before it asks, and
    /// this keeps the answer the same should one ever get that far.
    init(_ error: LeaseError) {
        switch error {
        case .unknownSeat: self.init(code: "seat_closed", message: "This connection has ended.")
        case .seatBusy: self.init(code: "busy", message: "An action of yours is still running.")
        case .denied, .unidentifiedApp: self = .windowGone
        case .heldByAnotherSeat: self.init(code: "held_by_another_agent", message: "Another agent holds this window.")
        case .otherTabHeld:
            self.init(
                code: "tab_held_by_another_agent",
                message: "This window is a tab, and another agent holds another tab of the same window. Only one tab can be used at a time, so trying again does not help until that agent gives up its window or the person moves one of the tabs into a window of its own."
            )
        case .cancelled: self = .cancelled
        case .stopped: self = .stoppedMeanwhile
        case .inputNotReleased:
            self.init(
                code: "input_not_released",
                message: "Input of an earlier action has not ended in this window, so no agent can use it now. Other windows can be used. Trying this one again later can help, but it is not certain to."
            )
        }
    }

    init(_ error: PerceptionError) {
        switch error {
        case .permissionMissing:
            self.init(code: "permission_missing", message: "The person has not granted Polypointer the permission this needs.")
        case .windowGone: self = .windowGone
        case .ambiguousWindow:
            self.init(code: "ambiguous_window", message: "This window cannot be told apart from another one.")
        case .staleElement:
            self.init(code: "stale_element", message: "The element named by 'within' is gone. Call observe again.")
        case .indistinctElement:
            self.init(
                code: "indistinct_element",
                message: "The element named by 'within' cannot be told apart from others. Observing again does not help. Leave out 'within' or name another element."
            )
        case .windowOnOtherSpace: self = .windowOnOtherSpace
        case .windowNotVisible:
            self.init(
                code: "window_not_visible",
                message: "The window is minimized, hidden or on another Space, so there is no current picture of it. Call observe without include_image."
            )
        case .windowTooLarge:
            self.init(
                code: "window_too_large",
                message: "The window is too large to read in time. Trying again does not help while it shows this much. Name an element in 'within', or make the window show less."
            )
        case .notReadable: self.init(code: "not_readable", message: "The window could not be read now. Try again later.")
        case .notCapturable:
            self.init(
                code: "not_capturable",
                message: "No picture can be made of this window. Use its elements: call observe without include_image."
            )
        case .picturesUsedUp:
            self.init(
                code: "pictures_used_up",
                message: "Too many earlier pictures were never finished, so no new one is taken. Trying again does not help. Call observe without include_image."
            )
        case .noElements: self = .noElements
        }
    }
}

extension ObservedElement {
    var fields: Value {
        var fields: [String: Value] = ["ref": .string(ref.token), "role": .string(role)]
        if let label { fields["label"] = .string(label) }
        if isNameUnanswered { fields["name_unreadable"] = .bool(true) }
        if let value { fields["value"] = .string(value) }
        if let frame {
            fields["frame"] = [
                "x": .double(frame.origin.x), "y": .double(frame.origin.y),
                "width": .double(frame.width), "height": .double(frame.height),
            ]
        }
        return .object(fields)
    }
}

extension CallTool.Result {
    /// The same JSON as text and as structured content. Untrusted text stays inside JSON strings,
    /// so it cannot pass for a field or a message of its own.
    static func json(_ fields: [String: Value], image: ObservedImage? = nil, isError: Bool = false) throws -> CallTool.Result {
        let value = Value.object(fields)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var content: [Tool.Content] = [.text(String(decoding: try encoder.encode(value), as: UTF8.self))]
        if let image { content.append(.image(image.data, mimeType: image.mimeType)) }
        return CallTool.Result(content: content, structuredContent: Optional.some(value), isError: isError)
    }
}
