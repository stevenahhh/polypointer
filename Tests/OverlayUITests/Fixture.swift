import CoreGraphics
@_spi(PermitMint) import SeatCore
@testable import OverlayUI

enum Fixture {
    static let window = WindowRef(pid: 200, windowID: 10)
    static let otherWindow = WindowRef(pid: 200, windowID: 11)
    static let display = Display(
        id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visibleFrame: CGRect(x: 0, y: 30, width: 1440, height: 800)
    )
    static let secondDisplay = Display(
        id: 2, frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080), visibleFrame: CGRect(x: 1440, y: 30, width: 1920, height: 1050)
    )
    /// The smallest scaled resolution of a current Mac laptop, less the menu bar and a large Dock.
    static let smallestDisplay = Display(
        id: 3, frame: CGRect(x: 0, y: 0, width: 1024, height: 640), visibleFrame: CGRect(x: 0, y: 38, width: 1024, height: 512)
    )
    static let request = request(label: "Send")
    static let pausedApp = paused("Editor")
    /// One prompt of each kind.
    static let prompts: [PromptSubject] = [.action(request), .newApp(app(.unproven)), .resume(after: nil), .pausedApp(pausedApp)]

    static func app(_ signer: ProgramSigner, name: String? = "Tool", path: String? = nil) -> ConnectingApp {
        ConnectingApp(signer: signer, claimedName: name, path: path)
    }

    static func paused(
        _ name: String?, identifier: String = "com.example.editor", _ change: PausedApp.Change = .appCameForward, mayBePerson: Bool = false
    ) -> PausedApp {
        PausedApp(identifier: identifier, name: name, change: change, mayBePerson: mayBePerson)
    }

    static func seat(_ slot: Int, serial: UInt64? = nil) -> SeatID { SeatID(slot: slot, serial: serial ?? UInt64(slot + 1)) }

    static func request(
        label: String?, names: [String] = [], slot: Int = 0, intent: IntentKind = .click, reason: ConfirmationReason = .risk(.risky),
        surroundings: Surroundings = .none, textsChanged: Bool = false, isNotProven: Bool = false
    ) -> ConfirmationRequest {
        ConfirmationRequest(
            seat: seat(slot), window: window, intent: intent, reason: reason, label: label, names: names,
            surroundings: surroundings, isNotProven: isNotProven, textsChangedAfterApproval: textsChanged
        )
    }

    static func receipt(_ seat: SeatID, _ outcome: ActionReceipt.Outcome) -> ActionReceipt {
        ActionReceipt(
            seat: seat, intent: .click, outcome: outcome, backend: .cdp, proximity: .otherApp, guardReport: .clean, unreleased: []
        )
    }

    static func acting(_ seat: SeatID, _ target: Target?, _ kind: IntentKind = .click) -> CursorEvent {
        .acting(seat, window, kind, target, .cdp)
    }
}
