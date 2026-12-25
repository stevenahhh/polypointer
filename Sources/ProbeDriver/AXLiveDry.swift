import AppKit
@_spi(ContentCase) import AXDriver
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine
import SystemKit

/// `ax-live --dry`: the whole look of the accessibility driver before an action, on a real window, and nothing is pressed or set. It does
/// not stop at the first refusal: every check of both looks is evaluated, and each that would refuse is listed with its role and the part
/// that differed or was unread, and where an unread part is and which place of the driver made it so. A look at one case takes a few
/// milliseconds, so one run shows what stops the driver in `press`, `text`, `replaced` and `same-app` and what an ordinary window of
/// AppKit answers (a list, a check box, a toolbar, a secure field, a pop-up). The path is that of the product from `perform` on without
/// the engine: the lease, the risk check and the permit come before it, and the ticket after.
///
/// What each case has to show is fixed in `Expected`, before any run: `press` and `text` no refusal at all, `replaced` the refusal
/// `staleElement` first, at the tab bar or at the path, whichever of the two the product asks first (a button directly in the window is
/// the first element of its path, so the tab bar notices it), `sameApp` the refusal `commandGoesElsewhere` first and at `askPerson`.
/// The other windows only list. The exit code is 0 when the four hold.
enum AXLiveDry {
    enum Expected: Equatable {
        case nothing
        case refusal(ActionError, at: [String])
        case listOnly
    }

    static func holds(_ found: [DryFinding], _ expected: Expected) -> Bool {
        switch expected {
        case .nothing: found.isEmpty
        case .refusal(let error, let checks): found.first.map { $0.refusal == error && checks.contains($0.check) } ?? false
        case .listOnly: true
        }
    }

    /// A finding as the log has it. `origins` names, for an element, each unread part and the place that made it so.
    static func row(_ found: DryFinding, origins: (AXElement) -> [String]) -> [String: Any] {
        [
            "look": found.look, "check": found.check, "refusal": "\(found.refusal)", "role": found.role ?? "none",
            "part": found.part?.rawValue ?? "none",
            "unread": found.unread.map { ["part": $0.part, "path": $0.path, "origins": origins($0.element)] as [String: Any] },
        ]
    }

    private struct Case: Sendable {
        let name: String
        let expected: Expected
        let pick: @Sendable (ElementSnapshot) -> Bool
        let intent: @Sendable (ElementRef) -> Intent
        /// ProbeTarget exchanges the button after `observe`.
        var exchanges = false
    }

    private static func click(_ ref: ElementRef) -> Intent { .click(.element(ref)) }
    private static func type(_ ref: ElementRef) -> Intent { .typeText("ax-live-dry", into: .element(ref)) }

    private static let inWindowB: [Case] = [
        Case(name: "press", expected: .nothing, pick: { $0.role == "AXButton" && $0.label == "Press" }, intent: click),
        Case(name: "text", expected: .nothing, pick: { $0.role == "AXTextField" }, intent: type),
        Case(
            name: "replaced", expected: .refusal(.notDispatched(.staleElement), at: ["outsideOfTabBar", "checkPath"]),
            pick: { $0.role == "AXButton" && $0.label == "Press" }, intent: click, exchanges: true),
    ]

    private static let others: [Case] = [
        Case(name: "checkBox", expected: .listOnly, pick: { $0.role == "AXCheckBox" }, intent: click),
        Case(name: "popUp", expected: .listOnly, pick: { $0.role == "AXPopUpButton" }, intent: click),
        Case(name: "list", expected: .listOnly, pick: { ["AXRow", "AXCell"].contains($0.role) }, intent: click),
        Case(name: "toolbar", expected: .listOnly, pick: { $0.label == "Toolbar Command" }, intent: click),
        Case(name: "secureFieldClick", expected: .listOnly, pick: { $0.role == "AXSecureTextField" }, intent: click),
        Case(name: "secureFieldType", expected: .listOnly, pick: { $0.role == "AXSecureTextField" }, intent: type),
    ]

    private static let sameApp = Case(
        name: "sameApp", expected: .refusal(.notDispatched(.commandGoesElsewhere), at: ["askPerson"]),
        pick: { $0.role == "AXButton" && $0.label == "Press" }, intent: click)

    @MainActor
    static func run() async -> Int32 {
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }
        guard let log = GateLog(gate: "ax-live", settings: ["case": "dry"], planned: inWindowB.count + others.count + 1) else {
            return ExitCode.failure
        }
        let rig: FocusRig
        switch await FocusRig.start(log) {
        case .over(let code): return code
        case .ready(let ready): rig = ready
        }
        do {
            let clock = SystemEngineClock(), services = SystemServices(clock: clock)
            services.start()
            let trail = EventTrail(clock: clock)
            let driver = AccessibilityDriver(services: services, clock: clock, trail: trail)
            let window = WindowRef(pid: rig.session.pid, windowID: UInt32(rig.spots.covered.window))
            let session = rig.session

            // ProbeDriver is in front with a window over B, as in the cases that press.
            _ = try await FocusRig.answer(["cmd": "key", "win": "B"], session)
            await OverlayStage.startAppKit()
            let cover = CoverWindow(over: rig.frameOfB)
            await Events.comeToFront(rig)
            try await Events.makeMain("B", rig, cover)
            let (state, found) = try await Events.look(rig, cover, rig.spots.covered, since: session.mark, main: "B")
            let holds = AXLive.behindHolds(found, state: state)
            log.note("setup", detail: ["holds": holds, "unmet": AXLive.unmet(holds, state: state, main: await rig.hands.mainWindow())])

            var kept = 0
            for each in inWindowB {
                if try await dry(each, driver, trail, window, session, log) { kept += 1 }
            }
            for extra in ["controls", "checkBox", "toolbar"] { _ = try await FocusRig.answer(["cmd": extra, "win": "B", "on": true], session) }
            _ = await OverlayStage.wait(2) { ((try? await driver.observe(window))?.elements.contains { $0.role == "AXPopUpButton" }) == true }
            for each in others { _ = try await dry(each, driver, trail, window, session, log) }

            // The person uses ProbeTarget: its window A is the key one and the app is in front.
            _ = try await FocusRig.answer(["cmd": "focus", "win": "A"], session)
            let a = WindowRef(pid: session.pid, windowID: UInt32(rig.numberOfA))
            _ = await OverlayStage.wait(2) { await services.personIsIn(a) }
            if try await dry(sameApp, driver, trail, window, session, log) { kept += 1 }

            log.finish(detail: ["casesAsExpected": kept, "cases": inWindowB.count + 1])
            Run.say("ax-live dry: \(kept) of \(inWindowB.count + 1) cases as expected")
            return kept == inWindowB.count + 1 ? ExitCode.ok : ExitCode.failure
        } catch {
            return FocusRig.stop(error, log)
        }
    }

    /// Whether the case showed what it had to.
    @MainActor
    private static func dry(
        _ each: Case, _ driver: AccessibilityDriver, _ trail: EventTrail, _ window: WindowRef, _ session: TargetSession, _ log: GateLog
    ) async throws -> Bool {
        let trial = log.start(sub: each.name, preconditions: [:])
        var detail: [String: Any] = ["expected": "\(each.expected)"]
        var found: [DryFinding] = []
        var isAsked = false
        do {
            let content = try await driver.observe(window)
            detail["complete"] = content.isComplete
            if let element = content.elements.first(where: each.pick) {
                if each.exchanges { _ = try await FocusRig.answer(["cmd": "button", "win": "B", "op": "replace"], session) }
                trail.begin()
                found = await driver.dryLook(each.intent(element.ref), in: window)
                isAsked = true
            } else {
                detail["notFound"] = Dictionary(content.elements.map { ($0.role, 1) }, uniquingKeysWith: +)
            }
        } catch let error as AXPerceptionError {
            detail["observe"] = "\(error)"
        }
        let state = await session.request(["cmd": "state"])
        detail["state"] = ["key": state?.string("key") ?? "none", "main": state?.string("main") ?? "none", "active": state?.bool("active") ?? false]
        detail["findings"] = found.map { row($0, origins: { element in (ContentCase.origins(of: element.raw) ?? []).map { "\($0.part) \($0.state) @ \($0.place)" } }) }
        let passes = isAsked && holds(found, each.expected)
        let metrics: [String: Double] = ["findings": Double(found.count), "asked": isAsked ? 1 : 0]
        if !passes && each.expected != .listOnly { trial.fail(metrics) }
        trial.end(pass: each.expected == .listOnly ? isAsked : passes, metrics: metrics, detail: detail)
        let lines = found.map { "\($0.look). \($0.check) \($0.role ?? "none") \($0.part?.rawValue ?? "-") \($0.refusal)" }
        Run.say("ax-live dry \(each.name): \(isAsked ? (found.isEmpty ? "nothing refuses" : "\(found.count) refusals") : "not asked")"
            + (lines.isEmpty ? "" : ": " + lines.joined(separator: "; ")))
        return each.expected == .listOnly ? isAsked : passes
    }
}
