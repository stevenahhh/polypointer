import AppKit

/// The screen cases of todo 10: cursors, prompts, menu and stop shortcut on the real screen.
///   overlay --cases 2 | 3,4a | ...    cases a program can run, at most 50 trials
///   overlay --seats 4                 case 12, four cursors on every display
///   overlay --self-check              checks the harness without the screen
/// All but the last need `gui-run --log-dir DIR`, because these cases are no gate.
enum Overlay {
    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        if arguments == ["--hold-shortcut"] { return await OverlayCases.holdShortcut() }
        if arguments == ["--self-check"] { return await OverlayCheck.run() }
        guard let cases = cases(arguments) else {
            Run.say("usage: overlay --cases N[,N] (at most 50 trials, 4a and 4b only with 3) | --seats 4")
            return ExitCode.usage
        }
        guard let directory = ProcessInfo.processInfo.environment["POLY_LOG_DIR"], !directory.hasSuffix("/Gates/logs") else {
            Run.say("overlay needs gui-run --log-dir DIR; its log is no gate log")
            return ExitCode.usage
        }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }

        let tag = UInt64.random(in: 1...UInt64.max)
        let planned = cases.map(\.trials).reduce(0, +)
        guard let log = GateLog(gate: "overlay", settings: ["arguments": arguments.joined(separator: " ")], planned: planned) else {
            return ExitCode.failure
        }
        guard let sentinel = await HumanSentinel.guardRun(tag: tag) else { return ExitCode.notRun }
        await OverlayStage.startAppKit()
        let inbox = Inbox<Happening>()
        do {
            return try await run(cases, tag, log, sentinel, inbox)
        } catch {
            Run.say("\(error)")
            return ExitCode.failure
        }
    }

    private static func cases(_ arguments: [String]) -> [OverlayCase]? {
        guard arguments.count == 2 else { return nil }
        if arguments == ["--seats", "4"] { return [.fourSeats] }
        return arguments[0] == "--cases" ? OverlayCase.parse(arguments[1]) : nil
    }

    @MainActor
    private static func run(
        _ cases: [OverlayCase], _ tag: UInt64, _ log: GateLog, _ sentinel: HumanSentinel, _ inbox: Inbox<Happening>
    ) async throws -> Int32 {
        let session = try await TargetSession.launch(tag: tag, log: log)
        let stage = try OverlayStage(pid: session.pid)
        try await stage.start(in: CGRect(x: 200, y: 200, width: 400, height: 300))
        let field = ClickField()
        let receiver = ClickReceiver(tag: tag, inbox: inbox) { place(of: $0, stage, [field.field]) }
        defer { withExtendedLifetime(receiver) {} }
        let poster = OverlayPoster(tag: tag, sentinel: sentinel)
        if cases.contains(where: { [.plainClick, .forgedClick].contains($0) }) {
            field.show(beside: .zero)
            _ = await OverlayStage.wait(1) { OverlayStage.center(of: field.field).map { OverlayPoster.windowOnTop(at: $0) } == field.windowNumber }
            if let point = OverlayStage.center(of: field.field) {
                log.note("time of posted clicks", detail: await poster.measureTimes(at: point, on: field.windowNumber))
            }
            field.close()
            if !poster.changedTime.isEmpty, !Run.attended {
                Run.say("macOS changes the time of clicks posted at: \(poster.changedTime.map(\.rawValue).sorted().joined(separator: ", ")). "
                    + "The sentinel would take them for the owner, so these trials are skipped and the case stays untested. "
                    + "Run the same command with gui-run --attended, hands off, to measure them.")
            }
        }
        let passed = await OverlayCases(log: log, session: session, stage: stage, poster: poster, inbox: inbox).run(cases)
        log.finish()
        return passed ? ExitCode.ok : ExitCode.failure
    }

    /// Over which control an event of ProbeDriver lies.
    @MainActor
    private static func place(of event: NSEvent, _ stage: OverlayStage, _ fields: [NSView]) -> ClickFact.Place {
        guard let window = event.window, let content = window.contentView else { return .other }
        let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
        if let hit, fields.contains(where: { $0 === hit }) { return .field }
        guard window === stage.promptPanel else { return .other }
        if hit === stage.promptButtons?.allow { return .allow }
        return hit === stage.promptButtons?.deny ? .deny : .prompt
    }
}
