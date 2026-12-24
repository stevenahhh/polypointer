import AppKit

/// Control trials: A is key, a tagged key is posted to ProbeTarget, and A must stay key and
/// receive it.
///   selftest [--trials N]   N valid trials, 1...50 (default 20)
///     --announced-event     then post one announced key press without the tag: the run must go on
///     --unannounced-event   then post the same without announcing it: the sentinel must end the run
///   Both need a log directory other than Gates/logs.
/// The preconditions are checked before the key is posted. A state that is lost between trials is
/// logged with the outside activations since the previous trial; without one it is a failure.
/// Each trial also posts one tagged event through the session tap; `tapSawGeneratedEvent`
/// records that the human detector saw it without counting it as human input.
enum Selftest {
    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        var trials = 20
        if let flag = arguments.firstIndex(of: "--trials") {
            guard flag + 1 < arguments.count, let value = Int(arguments[flag + 1]), (1...50).contains(value) else {
                Run.say("--trials takes a number from 1 to 50 (one batch)")
                return ExitCode.usage
            }
            trials = value
        }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }

        let tag = UInt64.random(in: 1...UInt64.max)
        guard let log = GateLog(gate: "selftest", settings: [:], planned: trials) else { return ExitCode.failure }
        log.note("identity", detail: Identity.report)
        guard let sentinel = await HumanSentinel.guardRun(tag: tag) else { return ExitCode.notRun }
        let input = SyntheticInput(tag: tag)

        let beforeProbe = IdleReading.now()
        guard input.sessionTapProbe(), await sentinel.waitForTaggedEvents(atLeast: 1, timeout: 2) else {
            Run.say("the input sentinel did not observe its tagged probe event; human input detection is unproven")
            return ExitCode.failure
        }
        let afterProbe = IdleReading.now()
        let session: TargetSession
        do {
            session = try await TargetSession.launch(tag: tag, log: log)
        } catch {
            Run.say("\(error)")
            return ExitCode.failure
        }
        let afterLaunch = IdleReading.now()
        log.note("startup idle reset", detail: [
            "probeResetHid": !beforeProbe.notReset(by: afterProbe, \.hid),
            "probeResetCoreGraphics": !beforeProbe.notReset(by: afterProbe, \.coreGraphics),
            "launchResetHid": !afterProbe.notReset(by: afterLaunch, \.hid),
            "launchResetCoreGraphics": !afterProbe.notReset(by: afterLaunch, \.coreGraphics),
            "hidSeconds": [beforeProbe.hid, afterProbe.hid, afterLaunch.hid],
            "coreGraphicsSeconds": [beforeProbe.coreGraphics, afterProbe.coreGraphics, afterLaunch.coreGraphics],
        ])

        var valid = 0, invalid = 0, passes = 0, attempts = 0
        var previousEnd = session.mark, lostState = false
        let maxAttempts = trials + max(2, trials / 10)
        while valid < trials && attempts < maxAttempts {
            attempts += 1
            guard let before = await session.request(["cmd": "state"]) else {
                Run.say("ProbeTarget stopped answering")
                return ExitCode.failure
            }
            let preconditions: [String: Bool] = [
                "targetActive": before.bool("active") == true,
                "targetFrontmost": before.int("frontmostPid") == Int(session.pid),
                "aKey": before.string("key") == "A",
                "aFront": (before.fields["order"] as? [String])?.first == "A",
            ]
            if preconditions.values.contains(false) {
                invalid += 1
                let interference = session.interference(since: previousEnd)
                if valid > 0 && interference.isEmpty { lostState = true }
                log.skip(sub: "control", preconditions: preconditions, interference: interference)
                _ = await session.request(["cmd": "focus", "win": "A"])
                _ = await session.waitFor(from: session.mark, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == true }
                previousEnd = session.mark
                continue
            }

            let mark = session.mark
            let untaggedBefore = before.int("untaggedKeyEvents") ?? 0
            let code = SyntheticInput.letterKeys[(attempts - 1) % SyntheticInput.letterKeys.count]
            let trial = log.start(sub: "control", preconditions: preconditions)
            let idleBefore = IdleReading.now()
            guard input.key(code, to: session.pid) else {
                Run.say("cannot create a keyboard event")
                return ExitCode.failure
            }
            var keyChangeReported = false
            func reportKeyChange() {
                let count = session.events(since: mark).filter { $0.kind == "key" }.count
                if count > 0 && !keyChangeReported {
                    keyChangeReported = true
                    trial.fail(["keyChanges": Double(count)])
                }
            }
            let received = await session.waitFor(from: mark, timeout: 2) {
                $0.kind == "event" && $0.string("at") == "app" && $0.string("type") == "keyDown"
                    && $0.bool("tagged") == true && $0.int("keyCode") == Int(code)
            }
            let latency = ProcessInfo.processInfo.systemUptime - idleBefore.at
            let delivered = received?.string("win") == "A"
            if !delivered { trial.fail(["delivered": 0]) }
            reportKeyChange()
            _ = await session.waitFor(from: mark, timeout: 1) {
                $0.kind == "event" && $0.string("type") == "keyUp" && $0.int("keyCode") == Int(code)
            }
            reportKeyChange()
            let idleAfter = IdleReading.now()
            let seenBefore = sentinel.taggedEventsSeen
            let tapSaw = input.sessionTapProbe()
                ? await sentinel.waitForTaggedEvents(atLeast: seenBefore + 1, timeout: 1) : false
            if !tapSaw { trial.fail(["tapSawGeneratedEvent": 0]) }
            reportKeyChange()
            let after = await session.request(["cmd": "state"])
            reportKeyChange()

            let during = session.events(since: mark)
            let keyChanges = during.filter { $0.kind == "key" }.count
            let untagged = max(0, (after?.int("untaggedKeyEvents") ?? untaggedBefore) - untaggedBefore)
            if untagged > 0 { trial.fail(["untaggedKeyEvents": Double(untagged)]) }
            let stillInA = after?.string("key") == "A" && after?.bool("active") == true
            if !stillInA { trial.fail([:]) }
            let pass = delivered && stillInA && keyChanges == 0 && untagged == 0 && tapSaw
            let counted = trial.end(
                pass: pass,
                metrics: [
                    "latencyMs": latency * 1000,
                    "delivered": delivered ? 1 : 0,
                    "keyChanges": Double(keyChanges),
                    "untaggedKeyEvents": Double(untagged),
                    "tapSawGeneratedEvent": tapSaw ? 1 : 0,
                    "hidIdleReset": idleBefore.notReset(by: idleAfter, \.hid) ? 0 : 1,
                    "cgIdleReset": idleBefore.notReset(by: idleAfter, \.coreGraphics) ? 0 : 1,
                ],
                interference: session.interference(since: mark),
                detail: ["receivedIn": received?.string("win") ?? "none", "keyAfter": after?.string("key") ?? "none"])
            if counted {
                valid += 1
                if pass { passes += 1 }
            } else {
                invalid += 1
            }
            previousEnd = mark
            if attempts == 1 { Run.stallMainIfRequested() }
        }

        for (flag, announced) in [("--announced-event", true), ("--unannounced-event", false)]
        where arguments.contains(flag) {
            guard await postUntaggedKey(announced: announced, sentinel) else { return ExitCode.failure }
        }
        log.finish(detail: ["sentinelSawTaggedEvents": sentinel.taggedEventsSeen])
        Run.say("selftest: \(valid)/\(trials) valid, \(passes) passed, \(invalid) invalid")
        return valid == trials && passes == trials && !lostState ? ExitCode.ok : ExitCode.failure
    }

    /// Presses and releases F18, which does nothing in any app, at the session tap and without the tag.
    @MainActor
    private static func postUntaggedKey(announced: Bool, _ sentinel: HumanSentinel) async -> Bool {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0x4F, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0x4F, keyDown: false)
        else { return false }
        guard announced else {
            Run.say("posting an event that was not announced")
            down.post(tap: .cgSessionEventTap)
            up.post(tap: .cgSessionEventTap)
            _ = await sentinel.waitForTaggedEvents(atLeast: .max, timeout: 2)
            Run.say("the event that was not announced did not end the run")
            return false
        }
        var isDown = false
        Run.atExit { if isDown { up.post(tap: .cgSessionEventTap) } }
        for event in [down, up] {
            let seen = sentinel.taggedEventsSeen
            guard sentinel.announce(event) else {
                Run.say("the event could not be announced")
                return false
            }
            event.post(tap: .cgSessionEventTap)
            isDown = event === down
            guard await sentinel.waitForTaggedEvents(atLeast: seen + 1, timeout: 1) else {
                Run.say("the announced event did not arrive")
                return false
            }
        }
        Run.say("the announced events were accepted")
        return true
    }
}
