import AppKit
import MCPHost

/// Whether Chrome starts without taking the front, and whether HTML5 drags work in its covered window.
///   browser-gate [--launches N] [--idle N] [--drags N] [--case NAME] [options]   N up to 50 in one run
///     --idle               launches whose window then stays open for 5 s and is not used
///     --case               coveredDrag (default), sameSiteIframe, crossOriginIframe, minimized, otherSpace
///     --launch-method      workspace (default), open-g-j, no-startup-window, restore-front, reuse
///     --no-anti-throttling, --no-focus-emulation   leave these aids out
///     --page no-drop-target   failure drill, only with gui-run --log-dir: every drag must fail
///   browser-gate --self-check PATH [--drags N] [--page no-drop-target]
///     the rules of the launch trials with a simulated app in front, then every drag case, in a
///     chrome-headless-shell: without a window, a log file or gui-run. PATH would get the grants of this
///     process, so it refuses to run in the installed app, and wherever a grant is held
/// A browser is started only inside of a launch trial, which goes from its start to its end. A browser
/// that is needed longer, by the drags or by the method reuse, closes only its window in that trial.
enum BrowserGate {
    enum Case: String, CaseIterable {
        case coveredDrag, sameSiteIframe, crossOriginIframe, minimized, otherSpace

        var frame: BrowserPages.Frame {
            switch self {
            case .sameSiteIframe: .sameSite
            case .crossOriginIframe: .crossOrigin
            case .coveredDrag, .minimized, .otherSpace: .none
            }
        }

        fileprivate var variants: [Drag.Route] { frame == .none ? [.inPage] : [.intoFrame, .outOfFrame] }

        /// The name of the precondition on the window, as Gates/thresholds.json declares it.
        var place: String {
            switch self {
            case .minimized: "windowMinimized"
            case .otherSpace: "windowOnOtherSpace"
            case .coveredDrag, .sameSiteIframe, .crossOriginIframe: "windowCovered"
            }
        }
    }

    struct Options {
        var launches = 0
        var idle = 0
        var drags = 0
        var dragCase = Case.coveredDrag
        var method = GateBrowser.Method.workspace
        var antiThrottling = true
        var focusEmulation = true
        var acceptsDrops = true
        var selfCheck: String?

        init?(_ arguments: [String]) {
            var rest = arguments[...]
            func number(_ text: String?) -> Int? { text.flatMap { Int($0) }.flatMap { (1...50).contains($0) ? $0 : nil } }
            while let flag = rest.popFirst() {
                switch flag {
                case "--launches":
                    guard let count = number(rest.popFirst()) else { return nil }
                    launches = count
                case "--idle":
                    guard let count = number(rest.popFirst()) else { return nil }
                    idle = count
                case "--drags":
                    guard let count = number(rest.popFirst()) else { return nil }
                    drags = count
                case "--case":
                    guard let value = rest.popFirst().flatMap(Case.init) else { return nil }
                    dragCase = value
                case "--launch-method":
                    guard let value = rest.popFirst().flatMap(GateBrowser.Method.init) else { return nil }
                    method = value
                case "--page":
                    guard rest.popFirst() == "no-drop-target" else { return nil }
                    acceptsDrops = false
                case "--no-anti-throttling": antiThrottling = false
                case "--no-focus-emulation": focusEmulation = false
                case "--self-check":
                    guard let path = rest.popFirst() else { return nil }
                    selfCheck = path
                default: return nil
                }
            }
            guard selfCheck != nil || launches + idle + drags > 0 else { return nil }
        }

        var settings: [String: Any] {
            [
                "launchMethod": method.rawValue, "antiThrottling": antiThrottling, "focusEmulation": focusEmulation,
                "page": acceptsDrops ? "drop-target" : "no-drop-target",
            ]
        }
    }

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        guard let options = Options(arguments) else {
            Run.say("usage: see Sources/ProbeDriver/BrowserGate.swift")
            return ExitCode.usage
        }
        if options.selfCheck != nil {
            do { _ = try SelfCheck.now() } catch {
                Run.say("the self-check starts another program, so it does not run here: \(error.rawValue)")
                return ExitCode.notRun
            }
        }
        do {
            let pages = try await BrowserPages.start()
            if let shell = options.selfCheck { return try await selfCheck(shell, options, pages) }
            let missing = Grant.missing
            guard missing.isEmpty else {
                Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
                return ExitCode.missingGrant
            }
            guard let log = GateLog(
                gate: "browser-background", settings: options.settings,
                planned: options.launches + options.idle + options.drags + (options.drags > 0 ? 1 : 0))  // one launch before the drags
            else { return ExitCode.failure }
            let tag = UInt64.random(in: 1...UInt64.max)
            guard await HumanSentinel.guardRun(tag: tag) != nil else { return ExitCode.notRun }
            let stage = Stage(session: try await TargetSession.launch(tag: tag, log: log), log: log)
            var passed = true
            if options.launches > 0 {
                let series = try await launches(options.launches, keeps: options.method == .reuse, options, pages, stage)
                if let kept = series.trials.last?.kept { try await stage.quit(kept) }
                try await stage.expectQuiet(after: "the last launch")
                passed = series.passed
            }
            if options.idle > 0 {
                passed = try await launches(options.idle, keeps: false, idle: idleSeconds, options, pages, stage).passed && passed
                try await stage.expectQuiet(after: "the last browser left alone")
            }
            if options.drags > 0 { passed = try await drags(options, pages, stage) && passed }
            log.finish()
            return passed ? ExitCode.ok : ExitCode.failure
        } catch {
            Run.say("\(error)")
            return ExitCode.failure
        }
    }

    // MARK: Launches

    struct Launch {
        let counted: Bool
        let passed: Bool
        let metrics: [String: Double]
        let notMeasured: [String: String]
        /// The browser that goes on running, without a window.
        let kept: GateBrowser?
    }

    /// How long the window of an idle trial stays open. Gates/thresholds.json asks for the same.
    static let idleSeconds = 5.0

    /// With `keeps` the first trial leaves its browser running, and the later ones open a window in it. With
    /// `idle` the window stays open for so many seconds and is left alone, and the trials are those of `idleOpen`.
    @MainActor
    static func launches(
        _ planned: Int, keeps: Bool, idle: Double? = nil, _ options: Options, _ pages: BrowserPages, _ stage: Stage
    ) async throws -> (passed: Bool, trials: [Launch]) {
        let url = pages.url(frame: .none, acceptsDrops: true)
        var trials: [Launch] = []
        let passed = try await stage.repeated(planned) { number in
            var running = trials.last?.kept
            if number == 0, let uncounted = running {
                // Its start did not count, so another one is measured.
                try await stage.quit(uncounted)
                running = nil
            }
            let holds = ["otherAppFrontmost": await stage.isFrontUntouched()]
            guard !holds.values.contains(false) else {
                stage.log.skip(sub: idle == nil ? "launch" : "idleOpen", preconditions: holds)
                await stage.bringTargetToFront()
                return nil
            }
            let launch = await launch(url, in: running, keeps: keeps, idle: idle, holds, options, stage)
            trials.append(launch)
            return (launch.counted, launch.passed)
        }
        return (passed, trials)
    }

    @MainActor
    private static func launch(
        _ url: String, in running: GateBrowser?, keeps: Bool, idle: Double?, _ holds: [String: Bool], _ options: Options,
        _ stage: Stage
    ) async -> Launch {
        let mark = stage.session.mark
        let trial = stage.log.start(sub: idle == nil ? "launch" : "idleOpen", preconditions: holds)
        var watch = Watch(trial: trial, session: stage.session, mark: mark)
        var metrics: [String: Double] = [:], notMeasured: [String: String] = [:]
        var problem = "none", browser = running, page: GateBrowser.Page?, kept: GateBrowser?
        let begin = ProcessInfo.processInfo.systemUptime
        do {
            if let running {
                try await running.openWindow(url)
            } else {
                browser = try await start(url, options, stage)
            }
            watch.look()
            page = try await browser?.page(url, timeout: 15)
            metrics["loadSeconds"] = ProcessInfo.processInfo.systemUptime - begin
        } catch {
            problem = "\(error)"
            trial.fail(["pageLoaded": 0])
            notMeasured["loadSeconds"] = "the page did not load"
        }
        metrics["pageLoaded"] = page == nil ? 0 : 1
        watch.look()
        var raised = 0
        func lookAtWindows() {
            let now = browser.map { stage.windowsOverTarget(of: $0.pid) } ?? 0
            if now > raised { trial.fail(["windowsOverFront": Double(now)]) }
            raised = max(raised, now)
        }
        // A browser can take the front a moment after its page is there.
        if let idle, page != nil {
            let opened = ProcessInfo.processInfo.systemUptime
            func openFor() -> Double { ProcessInfo.processInfo.systemUptime - opened }
            while openFor() < idle {
                _ = await stage.session.waitFor(from: stage.session.mark, timeout: min(Stage.lateChange, max(0.01, idle - openFor()))) {
                    Watch.isFrontChange($0)
                }
                watch.look()
                lookAtWindows()
            }
            metrics["openSeconds"] = openFor()
        } else {
            _ = await stage.session.waitFor(from: mark, timeout: Stage.lateChange) { Watch.isFrontChange($0) }
            if idle != nil { notMeasured["openSeconds"] = "the page did not load" }
        }
        watch.look()
        lookAtWindows()
        if let browser {
            metrics["windowsOverFront"] = Double(raised)
            if options.method == .restoreFront { await stage.bringTargetToFront() }
            var isClosed = false
            if keeps, let page {
                isClosed = await browser.closeWindow(page)
                if isClosed { kept = browser }
            }
            if kept == nil {
                let hasQuit = await stage.close(browser)
                if !keeps || page == nil { isClosed = hasQuit }
            }
            metrics["closed"] = isClosed ? 1 : 0
            if !isClosed { trial.fail(["closed": 0]) }
        } else {
            for name in ["windowsOverFront", "closed"] { notMeasured[name] = "the browser did not start" }
        }
        // The end of a browser must not move the front either.
        let isInFront = await stage.isTargetInFront()
        watch.look()
        if !isInFront {
            trial.fail([:])
            await stage.bringTargetToFront()
        }
        let passed = page != nil && metrics["closed"] == 1 && metrics["windowsOverFront"] == 0 && isInFront && watch.isClean
        metrics.merge(watch.metrics) { $1 }
        let counted = trial.end(
            pass: passed, metrics: metrics, notMeasured: notMeasured,
            detail: ["problem": problem, "opened": running == nil ? "browser" : "window"])
        return Launch(counted: counted, passed: passed, metrics: metrics, notMeasured: notMeasured, kept: kept)
    }

    /// Only for `launch`: a start outside of a trial would go unwatched.
    @MainActor
    private static func start(_ url: String, _ options: Options, _ stage: Stage) async throws -> GateBrowser {
        let browser = try await GateBrowser.start(
            options.method, url: url, antiThrottling: options.antiThrottling, executable: options.selfCheck
        ) {
            stage.log.process($0, role: .app)
        }
        stage.closeOnExit(browser)
        return browser
    }

    // MARK: Drags

    @MainActor
    private static func drags(_ options: Options, _ pages: BrowserPages, _ stage: Stage) async throws -> Bool {
        let dragCase = options.dragCase
        let url = pages.url(frame: dragCase.frame, acceptsDrops: options.acceptsDrops)
        let started = try await launches(1, keeps: true, options, pages, stage)
        guard let browser = started.trials.last?.kept else { return false }
        try await browser.openWindow(url)
        let page = try await browser.page(url, timeout: 15)
        try await stage.expectQuiet(after: "a second window opened")
        try await stage.place(browser, page, for: dragCase)
        try await Drag.prepare(browser.client, page, frame: dragCase.frame, emulatesFocus: options.focusEmulation)

        let passed = try await stage.repeated(options.drags) { number in
            let holds = [
                "otherAppFrontmost": await stage.isFrontUntouched(),
                dragCase.place: try await stage.isPlaced(browser, page, for: dragCase),
            ]
            let route = dragCase.variants[number % dragCase.variants.count]
            let variant = dragCase.variants.count > 1 ? route.rawValue : nil
            guard !holds.values.contains(false) else {
                stage.log.skip(sub: dragCase.rawValue, preconditions: holds, variant: variant)
                await stage.bringTargetToFront()
                return nil
            }
            let mark = stage.session.mark
            let trial = stage.log.start(sub: dragCase.rawValue, preconditions: holds, variant: variant)
            var watch = Watch(trial: trial, session: stage.session, mark: mark)
            let outcome = await Drag.perform(route, number: number, browser.client, page)
            watch.look()
            if !outcome.isTrusted { trial.fail(["trustedDrop": 0]) }
            if !outcome.isIntact { trial.fail(["payloadIntact": 0]) }
            if !outcome.isEnded { trial.fail(["dragEnded": 0]) }
            let isInFront = await stage.isTargetInFront()
            watch.look()
            if !isInFront { trial.fail([:]) }
            var metrics: [String: Double] = [
                "trustedDrop": outcome.isTrusted ? 1 : 0, "payloadIntact": outcome.isIntact ? 1 : 0,
                "dragEnded": outcome.isEnded ? 1 : 0, "dragSeconds": outcome.seconds,
            ]
            var notMeasured: [String: String] = [:]
            let isPlaced = try? await stage.isPlaced(browser, page, for: dragCase)
            if let isPlaced {
                metrics["leftPlace"] = isPlaced ? 0 : 1
                if !isPlaced { trial.fail(["leftPlace": 1]) }
            } else {
                notMeasured["leftPlace"] = "the browser did not say where its window is"
                trial.fail([:])
            }
            watch.look()
            if !isInFront { await stage.bringTargetToFront() }
            let passed = outcome.isClean && isInFront && isPlaced == true && watch.isClean
            let counted = trial.end(
                pass: passed, metrics: metrics.merging(watch.metrics) { $1 }, notMeasured: notMeasured,
                detail: ["problem": outcome.problem])
            return (counted, passed)
        }
        try await stage.quit(browser)
        try await stage.expectQuiet(after: "the last drag and the end of the browser")
        return passed && started.passed
    }

    // MARK: Self-check

    @MainActor
    private static func selfCheck(_ shell: String, _ options: Options, _ pages: BrowserPages) async throws -> Int32 {
        var passed = try await checkRules(shell, pages)
        for dragCase in [Case.coveredDrag, .sameSiteIframe, .crossOriginIframe] {
            let url = pages.url(frame: dragCase.frame, acceptsDrops: options.acceptsDrops)
            let browser = try await GateBrowser.start(.workspace, url: url, antiThrottling: true, executable: shell) { _ in }
            Run.atExit { browser.closeOnExit() }
            // As in a run of drags: the first window closes, and the drags get another one.
            guard await browser.closeWindow(try await browser.page(url, timeout: 15)) else {
                throw BrowserProbeError.unexpected("the first window did not close")
            }
            try await browser.openWindow(url)
            let page = try await browser.page(url, timeout: 15)
            try await Drag.prepare(browser.client, page, frame: dragCase.frame, emulatesFocus: options.focusEmulation)
            for route in dragCase.variants {
                var drops = 0, problems: Set<String> = []
                let count = max(options.drags, 1)
                for number in 0..<count {
                    let outcome = await Drag.perform(route, number: number, browser.client, page)
                    if outcome.isClean { drops += 1 }
                    if outcome.problem != "none" { problems.insert(outcome.problem) }
                }
                passed = passed && drops == count
                Run.write([
                    "type": "selfCheck", "case": dragCase.rawValue, "route": route.rawValue, "drags": count, "drops": drops,
                    "problems": problems.sorted(),
                ], to: STDOUT_FILENO)
            }
            let isClosed = await browser.close()
            if !isClosed { Run.say("the browser did not quit") }
            passed = passed && isClosed
        }
        return passed ? ExitCode.ok : ExitCode.failure
    }

    // MARK: What the person would notice

    /// Reports every change of the front or of the key window once, as soon as it is looked for.
    @MainActor
    private struct Watch {
        let trial: GateLog.Trial
        let session: any FrontApp
        let mark: Int
        private var frontChanges = 0
        private var keyChanges = 0

        init(trial: GateLog.Trial, session: any FrontApp, mark: Int) {
            self.trial = trial
            self.session = session
            self.mark = mark
        }

        static func isFrontChange(_ event: ProbeEvent) -> Bool {
            event.kind == "otherActivation" || event.kind == "active" && event.bool("isActive") == false
        }

        mutating func look() {
            let events = session.events(since: mark)
            // An activation is reported by the app that loses the front and by the system. It counts once.
            let front = max(
                events.filter { $0.kind == "otherActivation" }.count,
                events.filter { $0.kind == "active" && $0.bool("isActive") == false }.count)
            let key = events.filter { $0.kind == "key" && $0.bool("isKey") == false }.count
            if front > frontChanges { trial.fail(["frontmostChanges": Double(front)]) }
            if key > keyChanges { trial.fail(["keyWindowChanges": Double(key)]) }
            frontChanges = front
            keyChanges = key
        }

        var isClean: Bool { frontChanges == 0 && keyChanges == 0 }
        var metrics: [String: Double] {
            ["frontmostChanges": Double(frontChanges), "keyWindowChanges": Double(keyChanges)]
        }
    }

    /// ProbeTarget in front and the window of the browser behind it.
    @MainActor
    final class Stage {
        /// How long to wait for a change of the front that comes late.
        static let lateChange = 0.5
        /// Larger than the smallest window Chrome allows, and inside of any Mac's main display.
        private static let browserFrame = CGRect(x: 220, y: 160, width: 640, height: 480)
        /// The margin hides the shadow and the round corners of neither window.
        private static let coverFrame = browserFrame.insetBy(dx: -30, dy: -30)

        let session: any FrontApp
        let log: GateLog
        private let windowsOnScreen: @MainActor () -> [Window]
        private var open: [GateBrowser] = []
        private var lastEnd: (mark: Int, time: Double)

        init(session: any FrontApp, log: GateLog, windows: @escaping @MainActor () -> [Window] = Stage.windowsOnScreen) {
            self.session = session
            self.log = log
            windowsOnScreen = windows
            lastEnd = (session.mark, ProcessInfo.processInfo.systemUptime)
            Run.atExit { [weak self] in self?.open.forEach { $0.closeOnExit() } }
        }

        func closeOnExit(_ browser: GateBrowser) { open.append(browser) }

        func close(_ browser: GateBrowser) async -> Bool {
            let isClosed = await browser.close()
            open.removeAll { $0 === browser }
            return isClosed
        }

        func quit(_ browser: GateBrowser) async throws {
            guard await close(browser) else { throw BrowserProbeError.unexpected("the browser did not quit between two trials") }
        }

        /// Waits for a change of the front that comes late, and fails the run for one.
        func expectQuiet(after step: String) async throws {
            _ = await session.waitFor(from: lastEnd.mark, timeout: Self.lateChange) { Watch.isFrontChange($0) }
            try await checkFront(after: step)
        }

        /// Throws if the front changed since the last trial, also when it came back by itself. It is logged first, as
        /// a launch whose precondition was lost, which the checker counts as a failure. Only then is it repaired.
        func checkFront(after step: String) async throws {
            if await isFrontUntouched() { return }
            let change = session.events(since: lastEnd.mark).first(where: Watch.isFrontChange)?.fields["t"] as? Double
            log.note("the front changed between two trials", detail: [
                "after": step, "msAfterLastTrial": ((change ?? ProcessInfo.processInfo.systemUptime) - lastEnd.time) * 1000,
            ])
            log.skip(sub: "launch", preconditions: ["otherAppFrontmost": false])
            await bringTargetToFront()
            throw BrowserProbeError.unexpected("the front changed between two trials, after \(step)")
        }

        /// ProbeTarget is in front and was so ever since the last trial.
        func isFrontUntouched() async -> Bool {
            let isInFront = await isTargetInFront()
            return isInFront && !session.events(since: lastEnd.mark).contains(where: Watch.isFrontChange)
        }

        /// Runs `trial` until `planned` of them counted, and gives it the number that counted so far: a trial
        /// that does not count is repeated in the same direction. It answers nil for a trial that did not act, and
        /// otherwise whether it counted and whether it passed.
        func repeated(_ planned: Int, _ trial: (Int) async throws -> (counted: Bool, passed: Bool)?) async throws -> Bool {
            var counted = 0, passed = true
            for _ in 0..<(planned + max(2, planned / 10)) where counted < planned {
                let result = try await trial(counted)
                lastEnd = (session.mark, ProcessInfo.processInfo.systemUptime)
                guard let result else { continue }
                if result.counted { counted += 1 }
                passed = passed && result.passed
            }
            return passed && counted == planned
        }

        func isTargetInFront() async -> Bool {
            guard let state = await session.request(["cmd": "state"], timeout: 3) else { return false }
            return state.bool("active") == true && state.int("frontmostPid") == Int(session.pid) && state.string("key") == "A"
        }

        func bringTargetToFront() async {
            let mark = session.mark
            _ = await session.request(["cmd": "focus", "win": "A"], timeout: 3)
            guard await !isTargetInFront() else { return }
            _ = await session.waitFor(from: mark, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == true }
        }

        // MARK: Windows

        struct Window {
            let number: Int
            let pid: pid_t
            let frame: CGRect
        }

        /// The ordinary windows on screen, front to back.
        private static func windowsOnScreen() -> [Window] {
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[CFString: Any]] ?? []
            return list.compactMap { entry in
                guard entry[kCGWindowLayer] as? Int == 0, entry[kCGWindowAlpha] as? Double ?? 0 > 0,
                      let number = entry[kCGWindowNumber] as? Int, let pid = entry[kCGWindowOwnerPID] as? pid_t,
                      let frame = (entry[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) })
                else { return nil }
                return Window(number: number, pid: pid, frame: frame)
            }
        }

        /// How many windows of the browser are in front of a window of the target, whether or not they overlap.
        func windowsOverTarget(of pid: pid_t) -> Int {
            let windows = windowsOnScreen()
            return windows.enumerated().filter { index, window in
                window.pid == pid && windows[index...].contains { $0.pid == session.pid }
            }.count
        }

        private func isCovered(_ pid: pid_t) -> Bool {
            let windows = windowsOnScreen()
            let own = windows.enumerated().filter { $0.element.pid == pid }
            return !own.isEmpty && own.allSatisfy { index, window in
                windows[..<index].contains { $0.pid == session.pid && $0.frame.contains(window.frame) }
            }
        }

        /// It never gives ProbeTarget the front: nothing here may take it away.
        func place(_ browser: GateBrowser, _ page: GateBrowser.Page, for dragCase: Case) async throws {
            let frame = Self.browserFrame, cover = Self.coverFrame
            try await browser.setWindow(page, [
                "left": Int(frame.minX), "top": Int(frame.minY), "width": Int(frame.width), "height": Int(frame.height),
            ])
            switch dragCase {
            case .coveredDrag, .sameSiteIframe, .crossOriginIframe, .otherSpace: break
            case .minimized: try await browser.setWindow(page, ["windowState": "minimized"])
            }
            let answer = await session.request([
                "cmd": "frame", "win": "A", "x": cover.minX, "y": cover.minY, "w": cover.width, "h": cover.height,
            ], timeout: 3)
            guard answer?.bool("ok") == true else { throw BrowserProbeError.unexpected("ProbeTarget cannot set its frame") }
            if dragCase == .otherSpace { try await leaveSpaceOfBrowser() }
            // Minimizing and the change of the Space are animated.
            for _ in 0..<20 {
                try await checkFront(after: "the window was put into place")
                if try await isPlaced(browser, page, for: dragCase) { return }
                _ = await session.waitFor(from: session.mark, timeout: 0.25) { _ in false }
            }
            throw BrowserProbeError.unexpected("the window of the browser did not get into place: \(dragCase.place)")
        }

        /// ProbeTarget goes full screen, which gives it a Space of its own. A browser in full screen would come
        /// to the front, and macOS need not give the front back.
        private func leaveSpaceOfBrowser() async throws {
            let mark = session.mark
            _ = await session.request(["cmd": "fullscreen", "win": "A", "on": true], timeout: 3)
            guard await session.waitFor(from: mark, timeout: 8, { $0.kind == "fullscreen" && $0.bool("on") == true }) != nil else {
                throw BrowserProbeError.unexpected("ProbeTarget did not go full screen")
            }
        }

        func isPlaced(_ browser: GateBrowser, _ page: GateBrowser.Page, for dragCase: Case) async throws -> Bool {
            switch dragCase {
            case .coveredDrag, .sameSiteIframe, .crossOriginIframe: return isCovered(browser.pid)
            case .minimized, .otherSpace:
                guard !windowsOnScreen().contains(where: { $0.pid == browser.pid }) else { return false }
                // The windows of a hidden app are not on the screen either.
                guard NSRunningApplication(processIdentifier: browser.pid)?.isHidden != true else { return false }
                return try await browser.windowState(page) == (dragCase == .minimized ? "minimized" : "normal")
            }
        }
    }
}

/// One HTML5 drag over the DevTools protocol, by the sequence that probe P3 found.
@MainActor
private enum Drag {
    enum Route: String {
        case inPage, intoFrame, outOfFrame

        var start: CGPoint {
            self == .outOfFrame ? BrowserPages.Spot.inFrame(BrowserPages.Spot.card) : BrowserPages.Spot.card
        }
        var end: CGPoint {
            self == .intoFrame ? BrowserPages.Spot.inFrame(BrowserPages.Spot.zone) : BrowserPages.Spot.zone
        }
    }

    struct Outcome {
        var isTrusted = false
        var isIntact = false
        /// The page got exactly one `dragend`. Without it the page stays in the drag and no other one begins.
        var isEnded = false
        var problem = "none"
        var seconds = 0.0

        var isClean: Bool { isTrusted && isIntact && isEnded }
    }

    /// Throws when the frame is not in the process that its case is about: a cross-origin frame that shares
    /// the process of the page is another case, in which the browser refuses every drop.
    static func prepare(
        _ client: BrowserClient, _ page: GateBrowser.Page, frame: BrowserPages.Frame, emulatesFocus: Bool
    ) async throws {
        guard (page.frameSession != nil) == (frame == .crossOrigin) else {
            throw BrowserProbeError.unexpected("the frame of the page is not in the expected process")
        }
        try await client.call("Emulation.setFocusEmulationEnabled", ["enabled": emulatesFocus], session: page.session)
        for session in [page.session, page.frameSession].compactMap({ $0 }) {
            try await client.call("Input.setInterceptDrags", ["enabled": true], session: session)
        }
    }

    static func perform(_ route: Route, number: Int, _ client: BrowserClient, _ page: GateBrowser.Page) async -> Outcome {
        var outcome = Outcome()
        let payload = "drag \(number) 한글 \(UUID().uuidString)"
        let begin = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await client.evaluate("reset('\(payload)')", session: page.session, timeout: 2)
            try await drag(route, client, page)
            _ = try await client.evaluate("dropped()", session: page.session, timeout: 2)
            _ = try await client.evaluate("ended()", session: page.session, timeout: 2)
        } catch {
            outcome.problem = "\(error)"
        }
        outcome.seconds = ProcessInfo.processInfo.systemUptime - begin
        // Asked in any case: a drop that came although something failed is not a clean one.
        let seen = try? await client.evaluate("seen()", session: page.session, timeout: 2) as? [String: Any]
        let drops = seen?["drops"] as? [[String: Any]] ?? []
        outcome.isEnded = seen?["ends"] as? Int == 1
        guard drops.count == 1, let drop = drops.first, outcome.problem == "none" else {
            if drops.count > 1 { outcome.problem = "\(drops.count) drops" }
            return outcome
        }
        outcome.isTrusted = drop["trusted"] as? Bool == true && drop["inner"] as? Bool == (route == .intoFrame)
        outcome.isIntact = drop["data"] as? String == payload
        return outcome
    }

    private static func drag(_ route: Route, _ client: BrowserClient, _ page: GateBrowser.Page) async throws {
        let start = route.start, end = route.end, session = page.session
        func mouse(_ type: String, _ point: CGPoint, buttons: Int) async throws {
            try await client.call("Input.dispatchMouseEvent", [
                "type": type, "x": point.x, "y": point.y, "button": "left", "buttons": buttons,
                "clickCount": type == "mouseMoved" ? 0 : 1,
            ], session: session, timeout: 2)
        }
        let mark = client.mark
        var data: [String: Any] = ["items": [], "dragOperationsMask": 0]
        /// Ends the drag where it began: only the session of the frame that it came from can.
        func cancel() async throws {
            try await client.call(
                "Input.dispatchDragEvent", ["type": "dragCancel", "x": 0, "y": 0, "data": data],
                session: route == .outOfFrame ? page.frameSession ?? session : session, timeout: 2)
        }
        do {
            try await mouse("mousePressed", start, buttons: 1)
            for step in [8.0, 16.0] { try await mouse("mouseMoved", CGPoint(x: start.x + step, y: start.y), buttons: 1) }
            let begun = await client.first(from: mark, timeout: 2) { $0.method == "Input.dragIntercepted" }
            guard let begun, let given = begun.params["data"] as? [String: Any] else {
                throw BrowserProbeError.unanswered("no drag began")
            }
            data = given
            for type in ["dragEnter", "dragOver", "drop"] {
                try await client.call("Input.dispatchDragEvent", [
                    "type": type, "x": end.x, "y": end.y, "data": data,
                ], session: begun.session ?? session, timeout: 2)
            }
            try await mouse("mouseReleased", end, buttons: 0)
            // Within one process the drop ends the drag, and a cancel would end it twice. Between two it does not.
            if page.frameSession != nil { try await cancel() }
        } catch {
            // Otherwise the page stays inside the drag, and the next trial measures that.
            try? await mouse("mouseReleased", CGPoint(x: -10, y: -10), buttons: 0)
            try? await cancel()
            throw error
        }
    }
}

/// What the trials need of the app in front. The self-check simulates it.
@MainActor
protocol FrontApp: AnyObject {
    var pid: pid_t { get }
    var mark: Int { get }
    func request(_ command: [String: Any], timeout: Double) async -> ProbeEvent?
    func waitFor(from: Int, timeout: Double, _ predicate: @escaping (ProbeEvent) -> Bool) async -> ProbeEvent?
    func events(since mark: Int) -> ArraySlice<ProbeEvent>
}

extension TargetSession: FrontApp {}
