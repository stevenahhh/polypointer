import CoreGraphics
import Foundation

/// The rules of the launch trials, checked with real trials of a chrome-headless-shell and a simulated app in front.
extension BrowserGate {
    @MainActor
    static func checkRules(_ shell: String, _ pages: BrowserPages) async throws -> Bool {
        guard let options = Options(["--launches", "3", "--launch-method", "reuse", "--self-check", shell]),
              let broken = Options(["--launches", "1", "--self-check", "/nonexistent"]),
              let log = GateLog(gate: "browser-background", settings: options.settings, planned: 7)
        else { return false }
        var failed: [String] = []
        func expect(_ rule: String, _ holds: Bool) { if !holds { failed.append(rule) } }

        let quiet = SimulatedFront()
        var stage = Stage(session: quiet, log: log, windows: { [] })
        var series = try await launches(3, keeps: true, options, pages, stage)
        expect("a quiet reuse passes", series.passed && series.trials.count == 3)
        expect("reuse has one browser", Set(series.trials.map { $0.kept?.pid ?? 0 }).count == 1)
        if let kept = series.trials.last?.kept {
            let url = pages.url(frame: .none, acceptsDrops: true)
            try await kept.openWindow(url)
            let page = try await kept.page(url, timeout: 15)
            let desktop = Stage(session: quiet, log: log, windows: {
                quiet.isFullScreen ? [] : [Stage.Window(number: 1, pid: kept.pid, frame: CGRect(x: 0, y: 0, width: 9, height: 9))]
            })
            expect("the app in front leaves the Space of the browser", (try? await desktop.place(kept, page, for: .otherSpace)) != nil)
            let moved = SimulatedFront()
            moved.losesFrontOn = "frame"
            let over = Stage(session: moved, log: log, windows: {
                [Stage.Window(number: 1, pid: moved.pid, frame: CGRect(x: 0, y: 0, width: 9, height: 9)),
                 Stage.Window(number: 2, pid: kept.pid, frame: CGRect(x: 1, y: 1, width: 5, height: 5))]
            })
            expect("a front that is lost in the set-up fails the run", (try? await over.place(kept, page, for: .coveredDrag)) == nil)
            try await stage.quit(kept)
        }
        expect("a quiet end is accepted", (try? await stage.expectQuiet(after: "a check")) != nil)
        quiet.loseFront()
        expect("a front change after the last trial ends the run", (try? await stage.expectQuiet(after: "a check")) == nil)
        let flicker = SimulatedFront(), watched = Stage(session: flicker, log: log, windows: { [] })
        let wasUntouched = await watched.isFrontUntouched()
        flicker.loseFront()
        flicker.regainFront()
        let isUntouched = await watched.isFrontUntouched()
        expect("a front that was lost and came back between two trials is noticed", wasUntouched && !isUntouched)

        let robbed = SimulatedFront()
        var looks = 0
        stage = Stage(session: robbed, log: log, windows: {
            looks += 1
            if looks == 1 { robbed.loseFront() }
            return []
        })
        series = try await launches(3, keeps: true, options, pages, stage)
        if let kept = series.trials.last?.kept { try await stage.quit(kept) }
        expect("the first start of reuse is a trial", series.trials.first?.metrics["frontmostChanges"] == 1 && !series.passed)
        expect("the trials after it are clean", series.trials.dropFirst().map(\.passed) == [true, true])
        stage = Stage(session: SimulatedFront(), log: log, windows: { [] })
        let calm = try await launches(1, keeps: false, idle: 0.2, options, pages, stage).trials.first
        expect("a browser that is left alone and stays behind passes",
               calm?.passed == true && calm?.metrics["openSeconds"].map { $0 >= 0.2 } == true)
        let late = SimulatedFront()
        looks = 0
        stage = Stage(session: late, log: log, windows: {
            looks += 1
            if looks == 3 { late.loseFront() }
            return []
        })
        let woken = try await launches(1, keeps: false, idle: 0.2, options, pages, stage).trials.first
        expect("a browser that comes forward while it is left alone fails",
               woken?.passed == false && woken?.metrics["frontmostChanges"] == 1)
        let apart = [Stage.Window(number: 1, pid: 5, frame: CGRect(x: 0, y: 0, width: 9, height: 9)),
                     Stage.Window(number: 2, pid: quiet.pid, frame: CGRect(x: 50, y: 50, width: 9, height: 9))]
        expect("a window ahead counts without an overlap",
               Stage(session: quiet, log: log, windows: { apart }).windowsOverTarget(of: 5) == 1)
        expect("a window behind does not count",
               Stage(session: quiet, log: log, windows: { apart.reversed() }).windowsOverTarget(of: 5) == 0)
        stage = Stage(session: SimulatedFront(), log: log, windows: { [] })
        let unstarted = try await launches(1, keeps: false, broken, pages, stage).trials.first
        expect("nothing is invented about a browser that did not start",
               unstarted?.passed == false && unstarted.map { Set($0.notMeasured.keys) } == ["closed", "loadSeconds", "windowsOverFront"])
        expect("a run can be of idle browsers only", Options(["--idle", "20"])?.idle == 20 && Options(["--idle", "51"]) == nil)
        let subs = (((try? Data(contentsOf: URL(fileURLWithPath: "Gates/thresholds.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["gates"] as? [String: Any])?["browser-background"]
            .flatMap { ($0 as? [String: Any])?["subs"] as? [String: [String: Any]] }
        let bounds = (subs?["idleOpen"]?["metrics"] as? [String: [String: Any]])?["openSeconds"]?["bounds"] as? [String: [String: Double]]
        expect("the checker asks for the same time", bounds?["min"]?["min"] == idleSeconds)
        log.finish()
        Run.write(["type": "selfCheck", "case": "rules", "failed": failed], to: STDOUT_FILENO)
        return failed.isEmpty
    }
}

/// An app that is in front until `loseFront`, and again after a "focus" command.
@MainActor
private final class SimulatedFront: FrontApp {
    let pid = getpid()
    private var recorded: [ProbeEvent] = []
    private var isInFront = true
    private(set) var isFullScreen = false
    /// The command that makes another app come to the front.
    var losesFrontOn: String?

    var mark: Int { recorded.count }
    func events(since mark: Int) -> ArraySlice<ProbeEvent> { recorded[min(mark, recorded.count)...] }

    /// Nothing happens here by itself, so there is nothing to wait for.
    func waitFor(from: Int, timeout: Double, _ predicate: @escaping (ProbeEvent) -> Bool) async -> ProbeEvent? {
        events(since: from).first(where: predicate)
    }

    func request(_ command: [String: Any], timeout: Double) async -> ProbeEvent? {
        if command["cmd"] as? String == "focus" {
            isInFront = true
            record("active", ["isActive": true])
        }
        if command["cmd"] as? String == "fullscreen", let on = command["on"] as? Bool {
            isFullScreen = on
            record("fullscreen", ["win": "A", "on": on])
        }
        if let losesFrontOn, command["cmd"] as? String == losesFrontOn { loseFront() }
        return ProbeEvent(index: 0, fields: [
            "ok": true, "active": isInFront, "frontmostPid": isInFront ? Int(pid) : 1, "key": isInFront ? "A" : "none",
        ])
    }

    func loseFront() {
        isInFront = false
        record("otherActivation", [:])
        record("active", ["isActive": false])
        record("key", ["isKey": false])
    }

    /// The app comes back by itself.
    func regainFront() {
        isInFront = true
        record("active", ["isActive": true])
    }

    private func record(_ kind: String, _ fields: [String: Any]) {
        recorded.append(ProbeEvent(index: recorded.count, fields: fields.merging(["ev": kind]) { $1 }))
    }
}
