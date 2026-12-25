import AppKit

/// The screen cases of the overlay: cursors, prompts, menu and stop shortcut on the real screen.
///   overlay --cases 2 | 3,3w | ...    cases a program can run, at most 50 trials
///   overlay --seats 4                 case 12, four cursors on every display
///   overlay --guide clicks|screen     cases by the hand of the owner, only with gui-run --attended
///     --shortcut-by-hand              adds step 7, when posted shortcuts did not arrive in case 10a
///   overlay --self-check [DIR]        checks the harness without the screen; DIR gets the guide as images
/// Case 10s takes secure event input for a moment. It runs alone and only after ten minutes without input.
/// All but the last need `gui-run --log-dir DIR`, because these cases are no gate.
enum Overlay {
    private enum Mode {
        case cases([OverlayCase])
        case guide(OverlaySession.Part)
    }

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        if arguments == ["--hold-shortcut"] { return await OverlayCases.holdShortcut() }
        if arguments.first == "--self-check" { return await OverlayCheck.run(imagesIn: arguments.dropFirst().first) }
        guard let mode = mode(arguments) else {
            Run.say("usage: overlay --cases N[,N] (at most 50 trials) | --seats 4 | --guide clicks|screen [--shortcut-by-hand]")
            return ExitCode.usage
        }
        guard let directory = ProcessInfo.processInfo.environment["POLY_LOG_DIR"], !directory.hasSuffix("/Gates/logs") else {
            Run.say("overlay needs gui-run --log-dir DIR; its log is no gate log")
            return ExitCode.usage
        }
        if case .guide = mode, !Run.attended {
            Run.say("the guided session needs gui-run --attended")
            return ExitCode.usage
        }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }

        if case .cases(let cases) = mode, cases.contains(.secureField),
           Run.attended || !SecureInput.isIdleEnough(ProcessInfo.processInfo.environment["POLY_IDLE_SECONDS"])
        {
            Run.say("case 10s needs gui-run without --attended and \(Int(SecureInput.idleRequired)) s without any input before it")
            return ExitCode.notRun
        }

        let tag = UInt64.random(in: 1...UInt64.max)
        let planned = if case .cases(let cases) = mode { cases.map(\.trials).reduce(0, +) } else { 0 }
        guard let log = GateLog(gate: "overlay", settings: ["arguments": arguments.joined(separator: " ")], planned: planned) else {
            return ExitCode.failure
        }
        guard let sentinel = await HumanSentinel.guardRun(tag: tag) else { return ExitCode.notRun }
        await OverlayStage.startAppKit()
        let inbox = OverlayEventInbox<Happening>()
        do {
            switch mode {
            case .cases(let cases): return try await run(cases, tag, log, sentinel, inbox)
            case .guide(let part):
                return try await guide(part, byHand: arguments.contains("--shortcut-by-hand"), tag, log, sentinel, inbox)
            }
        } catch {
            Run.say("\(error)")
            return ExitCode.failure
        }
    }

    private static func mode(_ arguments: [String]) -> Mode? {
        guard arguments.count >= 2 else { return nil }
        switch (arguments[0], arguments[1]) {
        case ("--seats", "4") where arguments.count == 2: return .cases([.fourSeats])
        case ("--cases", let list) where arguments.count == 2: return OverlayCase.parse(list).map(Mode.cases)
        case ("--guide", let name) where arguments.count == 2 || name == "clicks" && Array(arguments[2...]) == ["--shortcut-by-hand"]:
            return OverlaySession.Part(rawValue: name).map(Mode.guide)
        default: return nil
        }
    }

    @MainActor
    private static func run(
        _ cases: [OverlayCase], _ tag: UInt64, _ log: GateLog, _ sentinel: HumanSentinel, _ inbox: OverlayEventInbox<Happening>
    ) async throws -> Int32 {
        let session = try await TargetSession.launch(tag: tag, log: log)
        let stage = try OverlayStage(pid: session.pid, hasSubmenu: true)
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

    @MainActor
    private static func guide(
        _ part: OverlaySession.Part, byHand: Bool, _ tag: UInt64, _ log: GateLog, _ sentinel: HumanSentinel,
        _ inbox: OverlayEventInbox<Happening>
    ) async throws -> Int32 {
        // A prompt must not time out while the owner reads. The product waits 60 s.
        let stage = try OverlayStage(pid: getpid(), promptTimeout: .seconds(900)) { inbox.add(.menuOpened) }
        try await stage.start(in: CGRect(x: 700, y: 300, width: 400, height: 300))
        let guide = GuideWindow(onButton: { inbox.add(.button($0)) }, onClose: { inbox.close() })
        let receiver = ClickReceiver(tag: tag, inbox: inbox) { place(of: $0, stage, [guide.field]) }
        let displays = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { inbox.add(.displaysChanged) } }
        defer {
            NotificationCenter.default.removeObserver(displays)
            withExtendedLifetime(receiver) {}
        }
        let session = OverlaySession(
            log: log, stage: stage, poster: OverlayPoster(tag: tag, sentinel: sentinel), inbox: inbox, guide: guide)
        return await session.run(part, shortcutByHand: byHand) { try await TargetSession.launch(tag: tag, log: log) }
    }

    /// Over which control an event of ProbeDriver lies.
    @MainActor
    private static func place(of event: NSEvent, _ stage: OverlayStage, _ fields: [NSView]) -> ClickFact.Place {
        guard let window = event.window else { return .nowhere }
        guard let content = window.contentView else { return .other }
        let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
        if let hit, fields.contains(where: { $0 === hit }) { return .field }
        guard window === stage.promptPanel else { return .other }
        if hit === stage.promptButtons?.allow { return .allow }
        return hit === stage.promptButtons?.deny ? .deny : .prompt
    }
}
