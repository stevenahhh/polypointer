import AppKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine
import SystemKit

/// A running ProbeTarget with the input sentinel, its windows, and the preconditions of a batch.
@MainActor
struct FocusRig {
    enum Start {
        case ready(FocusRig)
        case over(Int32)
    }

    let session: TargetSession
    let spot: FocusSpot
    let hands: LiveFocusHands
    let numberOfA: Int
    /// From the top left of the main display.
    let frameOfB: CGRect

    /// Starts the input sentinel and ProbeTarget and finds its windows. Whatever is missing is named in the log.
    static func start(_ log: GateLog) async -> Start {
        let tag = UInt64.random(in: 1...UInt64.max)
        guard let sentinel = await HumanSentinel.guardRun(tag: tag) else { return .over(ExitCode.notRun) }
        guard SyntheticInput(tag: tag).sessionTapProbe(), await sentinel.waitForTaggedEvents(atLeast: 1, timeout: 2) else {
            Run.say("the input sentinel did not observe its tagged probe event; human input detection is unproven")
            return .over(ExitCode.failure)
        }
        do {
            let session = try await TargetSession.launch(tag: tag, log: log)
            // The app is still coming to the front when it says that it is ready.
            _ = await session.waitFor(from: 0, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == true }
            let layout = try await answer(["cmd": "layout"], session)
            log.note("layout", detail: ["windows": layout.fields["windows"] ?? "none"])
            let spot = try FocusSpot.find(in: layout)
            let search = await LiveFocusHands.find(pid: session.pid)
            log.note("accessibility", detail: search.detail)
            let windows = layout.fields["windows"] as? [String: [String: Any]]
            guard let a = windows?["A"]?["number"] as? Int, let frame = windows?["B"].flatMap({ FocusSpot.rect($0["frame"]) })
            else { throw FocusMissing("layout: the number of A or the frame of B is missing") }
            return .ready(FocusRig(session: session, spot: spot, hands: try search.hands.get(), numberOfA: a, frameOfB: frame))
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

    /// The target gives the front to ProbeDriver.
    func comeToFront() async {
        let mark = session.mark
        _ = await session.request(["cmd": "yield", "pid": Int(getpid())])
        _ = await session.waitFor(from: mark, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == false }
    }

    func makeMain(_ window: String, _ cover: CoverWindow) async throws {
        _ = await hands.makeMain(window)
        cover.bringForward()
        let isReady = await Screen.wait(1) {
            guard NSApplication.shared.isActive, Screen.isInFront(cover.number, of: spot.window, in: Screen.windows()) else { return false }
            return await hands.mainWindow() == window
        }
        if !isReady { throw FocusMissing("ProbeDriver did not come to the front, or \(window) did not become the main window") }
    }

    /// The preconditions of a batch, and that the window is one of this run and still there. `mark` is the start of what is looked at.
    func look(_ cover: CoverWindow, since mark: Int, main: String?) async throws -> (state: ProbeEvent, holds: [String: Bool]) {
        let state = try await Self.answer(["cmd": "state"], session)
        let cameForward = session.events(since: mark).contains { $0.kind == "active" && $0.bool("isActive") == true }
        var holds = [
            "targetInactive": state.bool("active") == false && state.int("frontmostPid") != Int(session.pid) && !cameForward,
            "driverInFront": state.int("frontmostPid") == Int(getpid()),
            "driverOverB": Screen.isInFront(cover.number, of: spot.window, in: Screen.windows()),
            "isWindowOfThisRun": !session.exited && Screen.frame(of: spot.window, owner: session.pid)?.contains(spot.global) == true,
        ]
        if let main { holds["mainIs\(main)"] = await hands.mainWindow() == main }
        return (state, holds)
    }

    /// A seat of the real engine on `backends`, with the lease of `window`. Nobody answers a prompt here, so the harness approves all.
    static func openSeat(
        on window: WindowRef, backends: [any InputBackend], services: SystemServices, clock: SystemEngineClock
    ) async throws(FocusMissing) -> (host: SeatHost, seat: SeatID) {
        guard let denyList = try? LeaseDenyList.bundled() else { throw FocusMissing("the deny list cannot be read") }
        let host = SeatHost(
            backends: backends, humanFocus: services.focus, denyList: denyList, clock: clock, classifier: SafeRisk(), tabs: services.catalog)
        guard let seat = try? await host.engine.openSeat(),
              (try? await host.engine.lease(
                LeaseCandidate(window: window, bundleIdentifier: "local.polypointer.probe-target"), for: seat)) != nil
        else { throw FocusMissing("no seat for window B") }
        return (host, seat)
    }

    private struct SafeRisk: RiskClassifier {
        func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment { RiskAssessment(level: .safe) }
    }
}

extension SystemServices {
    /// Waits up to five seconds until this is seen as the window of the person.
    func personIsIn(_ window: SeatCore.WindowRef) async -> Bool {
        let clock = SystemEngineClock(), limit = clock.now + .seconds(5)
        while focus.trail(since: nil).current != .window(window), clock.now < limit {
            try? await clock.sleep(until: clock.now + .milliseconds(50))
        }
        return focus.trail(since: nil).current == .window(window)
    }
}
