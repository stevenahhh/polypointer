import AppKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine
import SystemKit
@_spi(CaptureProbe) import CaptureDriver

/// The screen cases of the capture driver. B is captured; A covers it or has the keys.
///   capture --case S1...S12 [--trials N]   one batch; without N as many as the case needs
///     S5, the first to run: the shadow, with B inactive and active, and the control that must be refused
///     S7 --change close|resize|resizeBack|move|moveDisplay   counts changes inside the picture call;
///        resizeBack reports the share of them that gave wrong points, without pass or fail
///     S8 [--state minimized|hidden|otherSpace]
///     S9 while the owner unplugs a display: it must go during a capture, otherwise untested
///     S12 types during the captures; like S7 it needs 50 hits, added up over the batches
///     S10 --copy APP, see scripts/capture-without-grant
///   capture --covered         S1                   capture --close-before      S6
///   capture --picture FILE    also writes the first good picture, only as task-13-polypointer.png
///   capture --self-check      reads drawn pictures; no screen, no grant
/// It needs `gui-run --log-dir DIR`, because it is no gate and Gates/logs refuses its log.
/// Exit codes: as in main.swift, and 2 when the case is untested or has too few hits. Never 0 then.
enum Capture {
    static let untested: Int32 = 2

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        if arguments.contains("--self-check") {
            let results = [PictureCheck.selfCheck(), CaptureRules.selfCheck()]
            return results.contains(false) ? ExitCode.failure : ExitCode.ok
        }
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        }
        if arguments.contains("--without-grant") {
            return await captureWithoutGrant(pid: value("--pid"), window: value("--window"), output: value("--output"))
        }
        let name = value("--case") ?? (arguments.contains("--covered") ? "S1" : arguments.contains("--close-before") ? "S6" : "")
        guard CaptureCases.names.contains(name) else {
            Run.say("usage: capture --case S1...S12 | --covered | --close-before | --self-check")
            return ExitCode.usage
        }
        let trials = value("--trials").map { Int($0) ?? 0 }
        guard trials.map({ (1...50).contains($0) }) ?? true else {
            Run.say("--trials takes a number from 1 to 50 (one batch)")
            return ExitCode.usage
        }
        let picture = value("--picture")
        guard picture.map({ ($0 as NSString).lastPathComponent == "task-13-polypointer.png" }) ?? true else {
            Run.say("--picture writes only task-13-polypointer.png")
            return ExitCode.usage
        }
        if ProcessInfo.processInfo.environment["POLY_LOG_DIR"]?.hasSuffix("/Gates/logs") == true {
            Run.say("capture is no gate; run it with gui-run --log-dir DIR")
            return ExitCode.usage
        }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }
        let tag = UInt64.random(in: 1...UInt64.max)
        let settings: [String: Any] = ["case": name, "change": value("--change") ?? "none"]
        guard let log = GateLog(gate: "capture", settings: settings, planned: trials ?? 0) else { return ExitCode.failure }
        guard await HumanSentinel.guardRun(tag: tag) != nil else { return ExitCode.notRun }
        let session: TargetSession
        do {
            session = try await TargetSession.launch(tag: tag, log: log)
        } catch {
            Run.say("\(error)")
            return ExitCode.failure
        }
        let cases = CaptureCases(
            name: name, trials: trials, picture: picture, session: session, log: log, input: SyntheticInput(tag: tag))
        do {
            try await cases.run(change: value("--change"), state: value("--state"), copy: value("--copy"))
        } catch {
            Run.say("\(name): \(error)")
            return ExitCode.failure
        }
        return cases.close()
    }

    /// S10, in the copy of this app that nobody granted anything. It never asks for a grant, and with one
    /// it captures nothing.
    @MainActor
    private static func captureWithoutGrant(pid: String?, window: String?, output: String?) async -> Int32 {
        guard let pid = pid.flatMap({ Int32($0) }), let number = window.flatMap({ UInt32($0) }), let output else {
            return ExitCode.usage
        }
        var report: [String: Any] = [
            "identifier": Bundle.main.bundleIdentifier ?? "none", "launchedByLaunchServices": getppid() == 1,
            "granted": Grant.screenRecording.isGranted,
        ]
        if !Grant.screenRecording.isGranted {
            let clock = SystemEngineClock()
            let probe = CaptureProbe(catalog: SystemServices(clock: clock).catalog, clock: clock)
            let (result, seen) = await probe.measuredCapture(WindowRef(pid: pid, windowID: number)) { true }
            if case .success = result { report["image"] = true }
            report["error"] = seen.error.map { "\($0)" } ?? "none"
            report["callsIntoCaptureKit"] = seen.callsIntoCaptureKit
        }
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
              Run.create(data, at: output) else { return ExitCode.failure }
        return ExitCode.ok
    }
}
