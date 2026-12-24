import AppKit

/// Control trials: A is key, a tagged key is posted to ProbeTarget, and A must stay key and
/// receive it. Each trial is checked for validity before and after (the target active and
/// frontmost, no other process activated); invalid trials are logged and never counted.
/// Every trial also records whether the generated event reset each idle clock; only the
/// human clock (HumanSentinel) must stay unreset, since it is the detector during a run.
///   selftest [--trials N]   N valid trials, 1...50 (default 20)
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
        let log = GateLog(handle: .standardOutput)
        log.meta(gate: "selftest", settings: ["trials": trials])
        log.note("identity", detail: Identity.report)

        guard let sentinel = HumanSentinel.guardRun(tag: tag) else {
            Run.say("cannot create the input sentinel tap")
            return ExitCode.missingGrant
        }

        let input = SyntheticInput(tag: tag)
        let probePosted = input.sessionTapProbe()
        let probeSeen = probePosted ? await sentinel.waitForTaggedEvents(atLeast: 1, timeout: 2) : false
        guard probeSeen else {
            Run.say("the input sentinel did not observe its tagged probe event; human input detection is unproven")
            return ExitCode.failure
        }
        log.note("sentinel live: observed and ignored a tagged session event")

        let session: TargetSession
        do {
            session = try await TargetSession.launch(tag: tag)
        } catch {
            Run.say("\(error)")
            return ExitCode.failure
        }
        let runStart = IdleReading.now(sentinel)
        var valid = 0, invalid = 0, passes = 0, attempts = 0

        while valid < trials && attempts < trials * 2 {
            attempts += 1
            guard let before = await session.request(["cmd": "state"]) else {
                Run.say("ProbeTarget stopped answering")
                break
            }
            if let reason = invalidity(before, pid: session.pid) {
                invalid += 1
                log.trial(sub: "control", index: attempts, valid: false, pass: false, metrics: [:], reason: "before: \(reason)")
                _ = await session.request(["cmd": "focus", "win": "A"])
                _ = await session.waitFor(from: session.mark, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == true }
                continue
            }

            let mark = session.mark
            let code = SyntheticInput.letterKeys[(attempts - 1) % SyntheticInput.letterKeys.count]
            let idleBefore = IdleReading.now(sentinel)
            guard input.key(code, to: session.pid) else {
                Run.say("cannot create a keyboard event")
                return ExitCode.failure
            }
            let received = await session.waitFor(from: mark, timeout: 2) {
                $0.kind == "event" && $0.string("at") == "app" && $0.string("type") == "keyDown"
                    && $0.bool("tagged") == true && $0.int("keyCode") == Int(code)
            }
            let latency = ProcessInfo.processInfo.systemUptime - idleBefore.at
            _ = await session.waitFor(from: mark, timeout: 1) {
                $0.kind == "event" && $0.string("type") == "keyUp" && $0.int("keyCode") == Int(code)
            }
            let after = await session.request(["cmd": "state"])
            let idleAfter = IdleReading.now(sentinel)

            let during = session.events(since: mark)
            var reason = after.flatMap { invalidity($0, pid: session.pid) } ?? (after == nil ? "no state reply" : nil)
            if reason == nil, during.contains(where: { $0.kind == "otherActivation" }) {
                reason = "another process activated"
            }
            if let reason {
                invalid += 1
                log.trial(sub: "control", index: attempts, valid: false, pass: false, metrics: [:], reason: "after: \(reason)")
                continue
            }
            let keyChanged = during.contains { $0.kind == "key" }
            let pass = received?.string("win") == "A" && after?.string("key") == "A" && !keyChanged
            valid += 1
            if pass { passes += 1 }
            log.trial(
                sub: "control", index: attempts, valid: true, pass: pass,
                metrics: [
                    "latencyMs": latency * 1000,
                    "keyChanges": Double(during.filter { $0.kind == "key" }.count),
                    "humanIdleReset": idleBefore.notReset(by: idleAfter, \.human) ? 0 : 1,
                    "hidIdleReset": idleBefore.notReset(by: idleAfter, \.hid) ? 0 : 1,
                    "cgIdleReset": idleBefore.notReset(by: idleAfter, \.coreGraphics) ? 0 : 1,
                ],
                detail: ["receivedIn": received?.string("win") ?? "none", "keyAfter": after?.string("key") ?? "none"])
        }

        let runEnd = IdleReading.now(sentinel)
        let summary: [String: Any] = [
            "type": "summary",
            "trialsRequested": trials,
            "valid": valid,
            "invalid": invalid,
            "passes": passes,
            "humanIdleNotResetOverRun": runStart.notReset(by: runEnd, \.human),
            "sentinelSawTaggedEvents": sentinel.taggedEventsSeen,
            "hidIdleNotResetOverRun": runStart.notReset(by: runEnd, \.hid),
            "cgIdleNotResetOverRun": runStart.notReset(by: runEnd, \.coreGraphics),
            "hidIdleSeconds": [runStart.hid, runEnd.hid],
            "cgIdleSeconds": [runStart.coreGraphics, runEnd.coreGraphics],
        ]
        log.write(summary)
        Run.say("selftest: \(valid)/\(trials) valid, \(passes) passed, \(invalid) invalid")
        return valid == trials && passes == trials ? ExitCode.ok : ExitCode.failure
    }

    @MainActor
    private static func invalidity(_ state: ProbeEvent, pid: pid_t) -> String? {
        if state.bool("active") != true { return "target not active" }
        if state.int("frontmostPid") != Int(pid) { return "target not frontmost" }
        if state.string("key") != "A" { return "A not key" }
        if (state.fields["order"] as? [String])?.first != "A" { return "A not front" }
        if state.int("untaggedKeyEvents") != 0 { return "untagged key events reached the target" }
        return nil
    }
}
