/// What one kill of the holder showed. Whether the takeover may be offered is decided by this, so nothing that is
/// missing counts as passed.
struct KillFacts {
    struct Click {
        let isDown: Bool
        /// The uptime at which ProbeTarget got it.
        let time: Double
    }

    /// Those of this trial, without the release by ProbeDriver.
    var clicks: [Click]
    /// The uptime. Nil when nobody was killed.
    var killedAt: Double?
    var staysDown: Bool
    var releasedByDriver: Bool
    var hardwareShowsIt: Bool?
    var answerMs: Double?
    /// The build of the installed watchdog.
    var watchdog: String

    var downs: Int { clicks.count { $0.isDown } }
    var upsBeforeKill: Int { clicks.count { !$0.isDown && $0.time <= killedAt ?? .infinity } }
    var upsAfterKill: Int { clicks.count { !$0.isDown && $0.time > killedAt ?? .infinity } }

    var releaseMs: Double? {
        killedAt.flatMap { killed in clicks.first { !$0.isDown && $0.time > killed }.map { ($0.time - killed) * 1000 } }
    }

    var releasedBy: String {
        if releasedByDriver { return "ProbeDriver" }
        return upsAfterKill > 0 ? "watchdog" : "nobody after the kill"
    }

    /// Everything that keeps it from being a pass.
    var missing: [String] {
        var missing: [String] = []
        if killedAt == nil { missing.append("nobody was killed") }
        if downs != 1 { missing.append("\(downs) presses instead of one") }
        if upsBeforeKill > 0 { missing.append("let go before the kill") }
        if upsAfterKill != 1 { missing.append("\(upsAfterKill) releases after the kill instead of one") }
        if let releaseMs, releaseMs > 1000 { missing.append("let go too late") }
        if staysDown { missing.append("the button stayed down") }
        if releasedByDriver { missing.append("ProbeDriver had to let go") }
        if hardwareShowsIt != false { missing.append("the hardware state showed the button, or it is not known") }
        if !(answerMs.map { $0 < 50 } ?? false) { missing.append("no answer of the watchdog below 50 ms") }
        if watchdog == "unknown" { missing.append("the build of the watchdog is not known") }
        return missing
    }

    var metrics: [String: Double] {
        var metrics: [String: Double] = [
            "downs": Double(downs), "upsBeforeKill": Double(upsBeforeKill), "upsAfterKill": Double(upsAfterKill),
            "staysDown": staysDown ? 1 : 0, "releasedByDriver": releasedByDriver ? 1 : 0,
        ]
        metrics["hardwareShowsIt"] = hardwareShowsIt.map { $0 ? 1 : 0 }
        metrics["answerMs"] = answerMs
        metrics["releaseMs"] = releaseMs
        return metrics
    }

    /// `guard --self-check`: the rules above, without a window, an event or a log.
    @MainActor
    static func check() -> Int32 {
        var failures = 0
        func check(_ name: String, _ holds: Bool) {
            if !holds { failures += 1 }
            Run.say("\(holds ? "ok" : "FAILED"): \(name)")
        }
        let good = KillFacts(
            clicks: [Click(isDown: true, time: 10), Click(isDown: false, time: 10.6)], killedAt: 10.5, staysDown: false,
            releasedByDriver: false, hardwareShowsIt: false, answerMs: 3, watchdog: "0123456789abcdef")
        func fails(_ change: (inout KillFacts) -> Void) -> Bool {
            var facts = good
            change(&facts)
            return !facts.missing.isEmpty
        }
        check("one release after the kill passes", good.missing.isEmpty && abs((good.releaseMs ?? 0) - 100) < 0.001)
        check("a release before the kill fails", fails { $0.clicks[1] = Click(isDown: false, time: 10.4) })
        check("one before and one after fails", fails { $0.clicks.append(Click(isDown: false, time: 10.4)) })
        check("two after the kill fail", fails { $0.clicks.append(Click(isDown: false, time: 10.7)) })
        check("no release fails", fails { $0.clicks.removeLast() })
        check("a late release fails", fails { $0.clicks[1] = Click(isDown: false, time: 11.6) })
        check("no press fails", fails { $0.clicks.removeFirst() })
        check("nobody killed fails", fails { $0.killedAt = nil })
        check("a button that stays down fails", fails { $0.staysDown = true })
        check("a release by ProbeDriver fails", fails { $0.releasedByDriver = true })
        check("a button that the hardware state shows fails, and one not known", fails { $0.hardwareShowsIt = true } && fails { $0.hardwareShowsIt = nil })
        check("a slow or missing answer fails", fails { $0.answerMs = 50 } && fails { $0.answerMs = nil })
        check("an unknown watchdog fails", fails { $0.watchdog = "unknown" })
        Run.say(failures == 0 ? "self-check passed" : "\(failures) checks failed")
        return failures == 0 ? ExitCode.ok : ExitCode.failure
    }
}
