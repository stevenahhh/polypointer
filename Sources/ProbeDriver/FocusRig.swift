import CoreGraphics
import Foundation

/// A running ProbeTarget with everything that focus-gate and other-app-gate need of it.
@MainActor
struct FocusRig {
    enum Start {
        case ready(FocusRig)
        case over(Int32)
    }

    let session: TargetSession
    let layout: ProbeEvent
    let spots: (covered: FocusSpot, exposed: FocusSpot)
    let hands: LiveFocusHands
    let numberOfA: Int
    /// From the top left of the main display.
    let frameOfB: CGRect
    let server = LiveServerWatch()

    enum Launch {
        case launched(tag: UInt64, session: TargetSession)
        case over(Int32)
    }

    /// Starts the input sentinel and ProbeTarget, and nothing else: it does not wait for the app or look at its windows.
    static func launch(_ log: GateLog) async -> Launch {
        let tag = UInt64.random(in: 1...UInt64.max)
        guard let sentinel = await HumanSentinel.guardRun(tag: tag) else { return .over(ExitCode.notRun) }
        guard SyntheticInput(tag: tag).sessionTapProbe(), await sentinel.waitForTaggedEvents(atLeast: 1, timeout: 2) else {
            Run.say("the input sentinel did not observe its tagged probe event; human input detection is unproven")
            return .over(ExitCode.failure)
        }
        do {
            return .launched(tag: tag, session: try await TargetSession.launch(tag: tag, log: log))
        } catch {
            return .over(stop(error, log))
        }
    }

    /// Starts the input sentinel and ProbeTarget and finds its windows. Whatever is missing is named in the log.
    static func start(_ log: GateLog, showing extras: [String] = []) async -> Start {
        let tag: UInt64, session: TargetSession
        switch await launch(log) {
        case .over(let code): return .over(code)
        case .launched(let launchedTag, let launched): (tag, session) = (launchedTag, launched)
        }
        do {
            // The app is still coming to the front when it says that it is ready.
            _ = await session.waitFor(from: 0, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == true }
            for extra in extras { _ = try await answer(["cmd": extra, "win": "B", "on": true], session) }
            let layout = try await answer(["cmd": "layout"], session)
            log.note("layout", detail: ["windows": layout.fields["windows"] ?? "none"])
            let spots = try FocusSpot.find(in: layout)
            let search = await LiveFocusHands.find(pid: session.pid, tag: tag)
            log.note("accessibility", detail: search.detail)
            let windows = layout.fields["windows"] as? [String: [String: Any]]
            guard let a = windows?["A"]?["number"] as? Int, let frame = windows?["B"].flatMap({ FocusSpot.rect($0["frame"]) })
            else { throw FocusMissing("layout: the number of A or the frame of B is missing") }
            return .ready(FocusRig(
                session: session, layout: layout, spots: spots, hands: try search.hands.get(), numberOfA: a, frameOfB: frame))
        } catch {
            return .over(stop(error, log))
        }
    }

    /// The reply of ProbeTarget, or an error that names the command it did not carry out.
    static func answer(_ command: [String: Any], _ session: TargetSession) async throws(FocusMissing) -> ProbeEvent {
        let name = command["cmd"] as? String ?? ""
        guard let reply = await session.request(command) else { throw FocusMissing("ProbeTarget did not answer \(name)") }
        guard reply.string("error") == nil, reply.bool("ok") != false else {
            throw FocusMissing("ProbeTarget refused \(name): \(reply.string("error") ?? "it answered ok false")")
        }
        return reply
    }

    static func stop(_ missing: any Error, _ log: GateLog) -> Int32 {
        log.note("stopped", detail: ["missing": "\(missing)"])
        Run.say("the gate stopped, \(missing)")
        return ExitCode.failure
    }

    /// macOS may have moved the windows. A new run places and measures them again.
    static func stopForDisplays() -> Int32 {
        Run.say("the gate stopped, the displays changed; run the same command again")
        GateLog.abortActive(.displaysChanged)
        return ExitCode.notRun
    }
}
