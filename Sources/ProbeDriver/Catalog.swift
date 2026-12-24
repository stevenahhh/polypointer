import SeatCore
import SeatEngine
import SystemKit

/// Does the window catalog tell the windows of ProbeTarget apart, and refuse when nobody could?
///   catalog   first windows A and B, which differ in title and place: each must match its own
///             accessibility window. Then B gets the title and frame of A: both must be ambiguous
///   catalog tabs   counts nothing: writes down how real tabs look from outside, see TabFacts
/// Needs the commands `title`, `frame` and `tabs` of ProbeTarget. It posts no event.
enum Catalog {
    private static let limit = Duration.seconds(2)
    private static let pause = Duration.milliseconds(100)

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        let isAboutTabs = arguments == ["tabs"]
        guard arguments.isEmpty || isAboutTabs else { return ExitCode.usage }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }
        let tag = UInt64.random(in: 1...UInt64.max)
        guard let log = GateLog(gate: "catalog", settings: isAboutTabs ? ["case": "tabs"] : [:], planned: isAboutTabs ? 0 : 2)
        else { return ExitCode.failure }
        guard await HumanSentinel.guardRun(tag: tag) != nil else { return ExitCode.notRun }
        let session: TargetSession
        do { session = try await TargetSession.launch(tag: tag, log: log) } catch {
            Run.say("\(error)")
            return ExitCode.failure
        }
        guard let numbers = await session.request(["cmd": "state"])?.fields["windowNumbers"] as? [String: Int],
              let a = numbers["A"], let b = numbers["B"]
        else {
            Run.say("ProbeTarget named no windows")
            return ExitCode.failure
        }
        if isAboutTabs {
            let isDone = await TabFacts(session: session, log: log, numbers: numbers).record()
            log.finish()
            Run.say("catalog tabs: \(isDone ? "every step was done" : "ProbeTarget did not do every step"); the facts are in the log")
            return isDone ? ExitCode.ok : ExitCode.failure
        }
        let clock = SystemEngineClock()
        let services = SystemServices(clock: clock)
        let windows = [a, b].map { WindowRef(pid: session.pid, windowID: UInt32($0)) }

        var trial = log.start(sub: "distinct", preconditions: [:])
        let apart = await listing(windows, services, clock) { $0.title == "A" && $1.title == "B" && $0.frame != $1.frame }
        let found = await [match(windows[0], services, clock), match(windows[1], services, clock)]
        var isDistinct = false
        if case .one(let first) = found[0], case .one(let second) = found[1] {
            isDistinct = apart && a != b && first.element != second.element && first.title == "A" && second.title == "B"
        }
        if !isDistinct { trial.fail(["distinct": 0]) }
        trial.end(
            pass: isDistinct, metrics: ["distinct": isDistinct ? 1 : 0],
            detail: ["listed": apart, "A": describe(found[0]), "B": describe(found[1])])

        guard let frame = (try? services.catalog.windows())?.first(where: { $0.window == windows[0] })?.frame,
              await session.request(["cmd": "title", "win": "B", "title": "A"])?.bool("ok") == true,
              await session.request([
                  "cmd": "frame", "win": "B", "x": Double(frame.minX), "y": Double(frame.minY),
                  "w": Double(frame.width), "h": Double(frame.height),
              ])?.bool("ok") == true
        else {
            Run.say("ProbeTarget did not arrange its windows, so the second case did not run")
            return ExitCode.failure
        }
        trial = log.start(sub: "ambiguous", preconditions: [:])
        let alike = await listing(windows, services, clock) { $0.title == $1.title && $0.frame == $1.frame }
        let twins = await [match(windows[0], services, clock), match(windows[1], services, clock)]
        let isAmbiguous = alike && twins.allSatisfy { if case .ambiguous = $0 { true } else { false } }
        if !isAmbiguous { trial.fail(["ambiguous": 0]) }
        trial.end(
            pass: isAmbiguous, metrics: ["ambiguous": isAmbiguous ? 1 : 0],
            detail: ["listed": alike, "A": describe(twins[0]), "B": describe(twins[1])])

        log.finish()
        Run.say("catalog: distinct \(isDistinct ? "passed" : "FAILED"), ambiguous \(isAmbiguous ? "passed" : "FAILED")")
        return isDistinct && isAmbiguous ? ExitCode.ok : ExitCode.failure
    }

    /// Whether the window server comes to list both windows as `expected`. It may be late after a change.
    @MainActor
    private static func listing(
        _ windows: [WindowRef], _ services: SystemServices, _ clock: SystemEngineClock,
        _ expected: (WindowInfo, WindowInfo) -> Bool
    ) async -> Bool {
        let deadline = clock.now + limit
        repeat {
            if let listed = try? services.catalog.windows(),
               let first = listed.first(where: { $0.window == windows[0] }),
               let second = listed.first(where: { $0.window == windows[1] }), expected(first, second)
            { return true }
            try? await clock.sleep(until: clock.now + pause)
        } while clock.now < deadline
        return false
    }

    /// The first answer other than `changed`, which means to ask again. Nil when there is none in time.
    @MainActor
    private static func match(
        _ window: WindowRef, _ services: SystemServices, _ clock: SystemEngineClock
    ) async -> WindowMatch<AXWindow>? {
        let deadline = clock.now + limit, catalog = services.catalog
        repeat {
            let answer = try? await services.lanes.withTurn(for: window.pid, until: deadline) { turn in
                try await turn.call(until: deadline) { try catalog.match(window) }
            }
            guard let answer else { return nil }
            if case .changed = answer {} else { return answer }
            try? await clock.sleep(until: clock.now + pause)
        } while clock.now < deadline
        return nil
    }

    private static func describe(_ match: WindowMatch<AXWindow>?) -> String {
        switch match {
        case .one: "one"
        case .ambiguous: "ambiguous"
        case .notFound: "notFound"
        case .changed: "changed"
        case nil: "no answer"
        }
    }
}
