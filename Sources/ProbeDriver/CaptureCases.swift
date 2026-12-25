import AppKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine
import SystemKit
@_spi(CaptureProbe) import CaptureDriver

/// One run of `ProbeDriver capture --case ...`; see Capture.swift.
@MainActor
final class CaptureCases {
    static let names = (1...12).map { "S\($0)" }
    private static let coverColor = CaptureRules.coverColor, attachedColor = CaptureRules.attachedColor
    /// The plan: a marker is found within one point.
    private static let markerLimit = 1.0

    struct Failure: Error, CustomStringConvertible { let description: String }
    /// Something the case needs did not happen.
    private struct Untested: Error { let what: String }

    private struct Scene {
        let window: WindowRef
        /// In global points, as the window server lists it.
        let frame: CGRect
        let markers: [Marker]
        let background: Color

        var size: CGSize { frame.size }
    }

    private struct Shot {
        let image: CapturedImage?
        let seen: CaptureMeasurement
        let startedNs: UInt64
        let endedNs: UInt64

        var milliseconds: Double { Double(endedNs - startedNs) / 1e6 }
    }

    private struct Display {
        let id: Int
        let frame: CGRect
        /// Without menu bar and Dock.
        let visible: CGRect
        let scale: Double
        let isScaled: Bool?
    }

    private struct Outcome {
        var pass = true
        var metrics: [String: Double] = [:]
        var detail: [String: Any] = [:]
        /// Events for the result of the case, added up only when nothing interfered with the trial.
        var tally: [String: Int] = [:]
        /// Neither passed nor failed yet; the case decides at its end.
        var isUndecided = false
    }

    private let name: String
    private let limit: Int?
    private var picture: String?
    private let session: TargetSession
    private let log: GateLog
    private let input: SyntheticInput
    private let clock = SystemEngineClock()
    private let catalog: WindowCatalog
    private let probe: CaptureProbe

    private var valid = 0, passed = 0, failed = 0
    private var errors: [String: Int] = [:]
    private var tally: [String: Int] = [:]
    private var untested: [String] = []
    private var summary: [String: Any] = [:]
    /// The case reports a number instead of passing.
    private var isMeasurement = false
    private var previousEnd = 0
    private var placed: Scene?
    private var capturing: Task<Shot, Never>?
    /// Where B goes on the main display.
    private var base = CGRect.zero

    init(
        name: String, trials: Int?, picture: String?, session: TargetSession, log: GateLog, input: SyntheticInput
    ) {
        self.name = name
        limit = trials
        self.picture = picture
        self.session = session
        self.log = log
        self.input = input
        catalog = SystemServices(clock: clock).catalog
        probe = CaptureProbe(catalog: catalog, clock: clock)
    }

    func run(change: String?, state: String?, copy: String?) async throws {
        try await ask("fill", ["win": "A", "color": Self.coverColor])
        previousEnd = session.mark
        do {
            guard let main = try await displays().first else { throw Failure(description: "no display") }
            base = try placeOfB(on: main)
            try await runCase(change: change, state: state, copy: copy)
        } catch let missing as Untested {
            untested.append(missing.what)
        }
    }

    private func runCase(change: String?, state: String?, copy: String?) async throws {
        switch name {
        case "S1": try await covered()
        case "S2": try await spanningDisplays()
        case "S3": try await partlyOffScreen()
        case "S4": try await large()
        case "S5": try await shadow()
        case "S6": try await closedBefore()
        case "S7": try await changing(change ?? "")
        case "S8": try await notVisible(state)
        case "S9": try await displayRemoved()
        case "S10": try await withoutGrant(copy)
        case "S11": try await attached()
        default: try await whileTyping()
        }
    }

    func close() -> Int32 {
        summary["valid"] = valid
        summary["passed"] = passed
        summary["failed"] = failed
        summary["errors"] = errors
        if !tally.isEmpty { summary["tally"] = tally }
        if !untested.isEmpty { summary["untested"] = untested }
        let good = isMeasurement ? "measured" : "passed"
        let result = failed > 0 ? "failed" : untested.isEmpty && valid > 0 ? good : "untested"
        summary["result"] = result
        log.finish(detail: summary)
        Run.say("capture \(name): \(result), \(passed) of \(valid) trials passed\(untested.isEmpty ? "" : "; untested: \(untested.joined(separator: ", "))")")
        return failed > 0 ? ExitCode.failure : result == good ? ExitCode.ok : Capture.untested
    }

    // MARK: Cases

    private func covered() async throws {
        let displays = try await displays()
        if !displays.contains(where: { $0.isScaled == true }) { untested.append("a scaled mode") }
        for display in displays {
            let scene = try await place(try placeOfB(on: display))
            let isCovered = try await ask("cover", ["win": "B", "by": "A"]).bool("covered") == true
            try await focus("A")
            let variant = "scale \(display.scale)\(display.isScaled == true ? ", scaled mode" : "")"
            try await repeated(limit ?? 5, variant: variant, holds: ["covered": isCovered], key: "A") { trial in
                await self.expectImage(scene, trial)
            }
        }
    }

    private func spanningDisplays() async throws {
        let displays = try await displays()
        for a in displays {
            for b in displays where a.scale != b.scale && a.id != b.id {
                let (left, top) = (max(a.frame.minX, b.frame.minX), max(a.frame.minY, b.frame.minY))
                let (right, bottom) = (min(a.frame.maxX, b.frame.maxX), min(a.frame.maxY, b.frame.maxY))
                var origin: CGPoint?
                if a.frame.maxX == b.frame.minX, bottom - top > 460 {
                    origin = CGPoint(x: a.frame.maxX - 240, y: top + 40)
                } else if a.frame.maxY == b.frame.minY, right - left > 500 {
                    origin = CGPoint(x: left + 10, y: a.frame.maxY - 200)
                }
                guard let origin else { continue }
                // B would then be shown on one of the two only, although its frame spans both.
                guard !NSScreen.screensHaveSeparateSpaces else {
                    throw Untested(what: "a window on two displays: every display has its own Space (Mission Control setting)")
                }
                let scene = try await place(CGRect(origin: origin, size: CaptureRules.sizeOfB))
                try await focus("A")
                return try await repeated(limit ?? 5, key: "A") { trial in await self.expectImage(scene, trial) }
            }
        }
        untested.append("two touching displays of different scale")
    }

    private func partlyOffScreen() async throws {
        let displays = try await displays()
        let size = CaptureRules.sizeOfB
        for display in displays {
            let f = display.frame
            let places: [(CGPoint, CGPoint)] = [
                (CGPoint(x: f.maxX - 240, y: f.minY + 120), CGPoint(x: f.maxX + 10, y: f.minY + 200)),
                (CGPoint(x: f.minX - 240, y: f.minY + 120), CGPoint(x: f.minX - 10, y: f.minY + 200)),
                (CGPoint(x: f.minX + 120, y: f.maxY - 200), CGPoint(x: f.minX + 200, y: f.maxY + 10)),
            ]
            for (origin, outside) in places where !displays.contains(where: { $0.frame.contains(outside) }) {
                let scene = try await place(CGRect(origin: origin, size: size))
                try await focus("A")
                return try await repeated(limit ?? 5, key: "A") { trial in await self.expectImage(scene, trial) }
            }
        }
        untested.append("a free edge of a display")
    }

    private func large() async throws {
        guard let display = try await displays().first else { throw Failure(description: "no display") }
        // A little more than the 2560 pixels that a picture may have on a side.
        let size = CGSize(width: (2800 / display.scale).rounded(), height: (1750 / display.scale).rounded())
        let frame = CGRect(origin: display.visible.origin, size: size)
        if !display.visible.contains(frame) {
            summary["partlyOffScreen"] = "B at \(CaptureRules.text(frame)), the display shows \(CaptureRules.text(display.visible))"
        }
        let scene = try await place(frame)
        try await focus("A")
        try await repeated(limit ?? 5, key: "A") { trial in
            var outcome = await self.expectImage(scene, trial)
            let side = outcome.metrics["longSidePixels"] ?? 0, scale = outcome.metrics["scale"] ?? 0
            if side > Double(CapturedImage.maxSide) || scale >= display.scale {
                trial.fail(["longSidePixels": side])
                outcome.pass = false
            }
            return outcome
        }
    }

    private func shadow() async throws {
        let scene = try await place(base)
        for isActive in [false, true] {
            let look = isActive ? "active" : "inactive", key = isActive ? "B" : "A"
            try await focus(key)
            // The normal pictures come first, because the control is worth something only after them.
            var normal = (pictures: 0, trials: 0)
            try await repeated(limit ?? 5, variant: look, key: key) { trial in
                let outcome = await self.expectImage(scene, trial)
                normal.trials += 1
                if outcome.metrics["image"] == 1 { normal.pictures += 1 }
                return outcome
            }
            try await repeated(limit ?? 5, variant: "control \(look)", key: key) { trial in
                let seen = await self.probe.measureWithShadow(scene.window) { true }
                let isRefused = CaptureRules.isRefusedAsShadow(seen.refusal, normal: normal)
                self.count(seen.error)
                if !isRefused { trial.fail(["refusedAsShadow": 0]) }
                return Outcome(
                    pass: isRefused, metrics: ["refusedAsShadow": isRefused ? 1 : 0, "normalPictures": Double(normal.pictures)],
                    detail: self.numbers(seen))
            }
        }
    }

    private func closedBefore() async throws {
        for _ in 0..<(limit ?? 5) {
            let scene = try await place(base)
            try await focus("A")
            try await requirePicture(scene)
            try await repeated(1, key: "A") { trial in
                let mark = self.session.mark
                let armed = await self.session.request(["cmd": "arm", "win": "B", "change": "close", "afterMs": 0])
                let closed = await self.session.waitFor(from: mark, timeout: 2) { $0.kind == "changed" }
                guard armed?.bool("ok") == true, closed != nil else { return self.harnessFailure(trial, "B did not close") }
                guard await self.untilGone(scene.window) else { return self.harnessFailure(trial, "B closed and is still listed") }
                return await self.expectError([.leaseLost], scene, trial)
            }
            try await ask("restore", ["win": "B"])
        }
    }

    /// A change counts as a hit only when it lies inside the picture call on one clock. The offset of
    /// that call is taken from the last capture, and the changes are spread over its length.
    /// resizeBack has no pass or fail for wrong points: it reports in what share of the hits they are wrong.
    private func changing(_ change: String) async throws {
        let allowed: [String: Set<CaptureError>] = [
            // A window that closes gets smaller first and may leave the screen before the list.
            "close": [.leaseLost, .geometryUncertain, .notOnScreen, .cancelled, .unavailable], "resize": [.geometryUncertain], "resizeBack": [.geometryUncertain], "move": [], "moveDisplay": [],
        ]
        guard let errorsAllowed = allowed[change] else { throw Failure(description: "--change is needed") }
        var scene = try await place(base)
        if change == "moveDisplay" {
            guard try await displays().count > 1 else { return untested.append("a second display") }
        }
        // As in the app, a capture ends with the lease of a window that closes. The picture call may never be answered.
        let closes = Task {
            for await closed in catalog.closedWindows where closed == placed?.window { capturing?.cancel() }
        }
        defer { closes.cancel() }
        try await focus("A")
        // The first picture of a process takes longer than the others, so its times do not count.
        var normal = try await requirePicture(scene).image
        var times: (offset: Double, length: Double)?
        let memory = CaptureRules.memoryMB()
        var batch = CaptureRules.CloseBatch()
        // Also when the loop ends early.
        defer { if change == "close" { decide(batch) } }
        for index in 0..<(limit ?? 50) {
            if change == "close", index > 0 { try await ask("restore", ["win": "B"]) }
            scene = try await place(base)
            if times == nil {
                // As long after the capture before it as a trial, because one right after another is faster.
                let shot = try await requirePicture(scene)
                if change == "close" { batch.addOrdinary(await difference(shot.image, from: normal)?.count) }
                (times, normal) = (Self.call(in: shot), shot.image)
                scene = try await place(base)
            }
            guard let call = times else { throw Failure(description: "the picture call has no times") }
            // As the app does with a leased window.
            let isWatched = try await catalog.watch(scene.window) == .watching
            let share = Double(index % 9 + 1) / 10
            try await repeated(1, variant: change, key: "A") { trial in
                let back = max(2, call.length * 0.3)
                var command: [String: Any] = [
                    "cmd": "arm", "win": "B", "change": change,
                    "afterMs": call.offset + call.length * (change == "resizeBack" ? share * 0.6 : share),
                ]
                if change == "resizeBack" { command["backAfterMs"] = back }
                let mark = self.session.mark
                let signs = change == "close" ? self.signsOfClose(scene.window) : nil
                async let armed = self.session.request(command)
                let shot = await self.shootWhileLeased(scene)
                guard await armed?.bool("ok") == true else { return self.harnessFailure(trial, "arm was refused") }
                let isLast: (ProbeEvent) -> Bool = {
                    $0.kind == "changed" && (change != "resizeBack" || $0.bool("back") == true)
                }
                guard let last = await self.session.waitFor(from: mark, timeout: 3, isLast) else {
                    return self.harnessFailure(trial, "the change did not come")
                }
                let changes = self.session.events(since: mark).filter { $0.kind == "changed" }
                var isHit = false, isExplained = false
                if let start = shot.seen.pictureStart,
                   let end = CaptureRules.endOfCall(change, answered: shot.seen.pictureEnd, givenUp: shot.endedNs),
                   let from = changes.first?.int("beforeNs"), let to = last.int("afterNs") {
                    isHit = CaptureRules.isInside(UInt64(from), UInt64(to), start, end)
                    if let before = shot.seen.lookupBeforePicture, let after = shot.seen.lookupAfterPicture,
                       let back = last.int("beforeNs") {
                        isExplained = CaptureRules.explainsWrongPoints(
                            change, began: UInt64(from), wayBack: UInt64(back)...UInt64(to), picture: start...end,
                            lookups: before...after)
                    }
                }
                // Nil after a trial that ended before its picture was there, so the next one measures afresh.
                times = Self.call(in: shot)

                var outcome: Outcome
                if shot.image != nil, shot.seen.windowSize != scene.size {
                    // The change came before the capture looked, so this is a picture of another layout.
                    outcome = Outcome(metrics: ["changedBefore": 1], detail: self.numbers(shot.seen))
                } else if shot.image != nil {
                    outcome = await self.judge(shot, scene, trial, acceptsWrongPoints: isExplained)
                    if isExplained, outcome.metrics["wrongPoints"] == 1 {
                        outcome.tally[isHit ? "hitsWithWrongPoints" : "wrongPointsBesideHits"] = 1
                    }
                } else {
                    // A picture from the moment of the other size can end before its lower border.
                    outcome = self.judgeError(shot, isExplained ? errorsAllowed.union([.borderEmpty]) : errorsAllowed, trial)
                }
                if change == "close", shot.image != nil, let closed = last.int("afterNs").map(UInt64.init) {
                    let difference = await self.difference(shot.image, from: normal)
                    outcome.metrics["differentPixels"] = Double(difference?.count ?? -1)
                    if let box = difference?.box, !box.isEmpty { outcome.detail["differentBox"] = box }
                    // A picture of another layout was not read, so nothing shows that it holds only the window.
                    let isOnlyB = outcome.pass && outcome.metrics["changedBefore"] == nil
                    if CaptureRules.isImageAfterClose(change, closed: closed, handedOut: shot.endedNs) {
                        outcome.tally["pictures after the close"] = 1
                        let ms = Double(shot.endedNs - closed) / 1e6
                        self.summary["latestPictureAfterCloseMs"] = max(ms, self.summary["latestPictureAfterCloseMs"] as? Double ?? 0)
                        switch batch.judgeLate(
                            isOnlyWindow: isOnlyB, differentPixels: difference?.count, closed: closed, handedOut: shot.endedNs) {
                        case .passed: break
                        case .failed:
                            trial.fail(["imageAfterClose": 1])
                            outcome.pass = false
                        case .undecided:
                            outcome.metrics["undecided"] = 1
                            (outcome.pass, outcome.isUndecided) = (false, true)
                        }
                    } else if isOnlyB {
                        batch.addOrdinary(difference?.count)
                    }
                }
                if shot.seen.pictureStart == nil { outcome.tally["ended before the picture call"] = 1 }
                if shot.seen.pictureStart != nil, shot.seen.pictureEnd == nil {
                    outcome.tally[shot.seen.pictureCallReturned ? "call returned, no answer" : "call did not return"] = 1
                }
                if isHit {
                    outcome.tally["hits"] = 1
                    if let error = shot.seen.error {
                        outcome.tally["refused: \(shot.seen.refusal?.rawValue ?? "\(error)")"] = 1
                    }
                }
                outcome.metrics["hit"] = isHit ? 1 : 0
                outcome.metrics["watched"] = isWatched ? 1 : 0
                if let signs, let closed = last.int("afterNs") {
                    var times = await signs.value
                    times["pictureEnd"] = shot.seen.pictureEnd
                    if shot.image != nil { times["handedOut"] = shot.endedNs }
                    for (name, at) in times { outcome.metrics["\(name)AfterCloseMs"] = (Double(at) - Double(closed)) / 1e6 }
                }
                if isWatched { outcome.tally["watched"] = 1 }
                return outcome
            }
        }
        if change == "close" {
            summary["memoryMB"] = ["before": memory ?? NSNull(), "after": CaptureRules.memoryMB() ?? NSNull()] as [String: Any]
        }
        let hits = tally["hits", default: 0]
        if change == "resizeBack" {
            isMeasurement = true
            let wrong = tally["hitsWithWrongPoints", default: 0]
            summary["shareOfHitsWithWrongPoints"] = hits > 0 ? Double(wrong) / Double(hits) : NSNull()
            Run.say("capture S7 resizeBack: wrong points in \(wrong) of \(hits) hits")
        }
        // Over all batches of one kind there must be 50, so a batch with fewer is no result of its own.
        if hits < 50 { untested.append("50 hits; this batch has \(hits), add up the batches") }
    }

    private func notVisible(_ only: String?) async throws {
        let all: [String] = ["minimized", "hidden", "otherSpace"]
        let states = all.filter { only == nil || $0 == only }
        guard !states.isEmpty else { throw Failure(description: "--state is minimized, hidden or otherSpace") }
        for state in states {
            let scene = try await place(base)
            try await focus("A")
            try await requirePicture(scene)
            let mark = session.mark
            let isOver: (ProbeEvent) -> Bool
            switch state {
            case "minimized":
                isOver = { $0.kind == "window" && $0.string("change") == "minimized" }
                try await ask("hide", ["win": "B", "how": "minimize"])
            case "hidden":
                isOver = { $0.kind == "app" && $0.string("change") == "hidden" }
                try await ask("hide", ["win": "B", "how": "hideApp"])
            default:
                // In full screen A has a Space of its own, and B stays behind on the other one.
                isOver = { $0.kind == "fullscreen" && $0.bool("on") == true }
                try await ask("fullscreen", ["win": "A", "on": true])
            }
            guard await session.waitFor(from: mark, timeout: 6, isOver) != nil else {
                untested.append(state)
                continue
            }
            await settle()
            await untilValid(limit ?? 3, state) {
                await self.run(variant: state, holds: ["reached": true]) { trial in
                    await self.expectError([.notOnScreen], scene, trial)
                }
            }
            let back = session.mark
            if state == "otherSpace" {
                try await ask("fullscreen", ["win": "A", "on": false])
                _ = await session.waitFor(from: back, timeout: 6) { $0.kind == "fullscreen" && $0.bool("on") == false }
            } else {
                try await ask("restore", ["win": "B"])
                _ = await session.waitFor(from: back, timeout: 6) { $0.kind == "window" || $0.kind == "app" }
            }
            await settle()
        }
    }

    private func displayRemoved() async throws {
        // One trial before the removal and three after it; the others watch, about a second each.
        let total = limit ?? 50, afterwards = 3
        guard total > afterwards + 1 else { throw Failure(description: "S9 needs --trials 5 or more") }
        let all = try await displays()
        guard all.count > 1, let display = all.last(where: { CGDisplayIsBuiltin(CGDirectDisplayID($0.id)) == 0 }) else {
            throw Untested(what: "a second display that can be unplugged")
        }
        let scene = try await place(try placeOfB(on: display))
        guard isInPlace(scene) else { throw Untested(what: "B on the second display") }
        await run(variant: "before", holds: ["displayPresent": Self.activeDisplays().contains(display.id)]) { trial in
            var outcome = await self.expectImage(scene, trial)
            if outcome.pass { outcome.tally["goodPicturesBefore"] = 1 }
            return outcome
        }
        guard tally["goodPicturesBefore"] != nil else { throw Untested(what: "a good picture before the removal") }

        Run.say("unplug the display that shows window B now")
        var watched = 0
        while watched < total - afterwards - 1, Self.activeDisplays().contains(display.id) {
            watched += 1
            await run(variant: "watching", holds: ["displayPresent": true]) { trial in
                await self.watchRemoval(of: display.id, scene, trial)
            }
        }
        guard tally["removedDuringCapture"] != nil else {
            let isThere = Self.activeDisplays().contains(display.id)
            throw Untested(what: isThere ? "a removed display" : "a removal during a capture; it came between two")
        }
        summary["removal"] = "the display list changed during a capture, or within 0.5 s after one without an image; "
            + "the display itself may have gone a little earlier"
        await settle()
        for _ in 0..<afterwards {
            await run(variant: "afterwards", holds: ["displayRemoved": !Self.activeDisplays().contains(display.id)]) { trial in
                let shot = await self.shoot(scene)
                var outcome = await self.imageOrExplainedError(shot, scene, trial)
                if shot.image != nil, outcome.pass { outcome.tally["goodPicturesAfterwards"] = 1 }
                return outcome
            }
        }
        if tally["goodPicturesAfterwards"] == nil { untested.append("a good picture after the removal") }
    }

    /// Captures for about a second, one right after the other, and reads every picture. It ends when the
    /// display went while a picture was read: the next capture could not tell anything about the removal.
    private func watchRemoval(of display: Int, _ scene: Scene, _ trial: GateLog.Trial) async -> Outcome {
        let end = clock.now + .seconds(1)
        var captures = 0.0
        var last = Outcome()
        while true {
            let present = Self.activeDisplays()
            guard present.contains(display) else {
                last.metrics["captures"] = captures
                last.metrics["removedBetweenCaptures"] = 1
                return last
            }
            let shot = await shoot(scene)
            captures += 1
            // The list can follow a little after the capture that the removal has ended.
            if shot.image == nil { try? await Task.sleep(for: .milliseconds(500)) }
            let isHit = CaptureRules.wasRemoved(display, before: present, after: Self.activeDisplays())
            var outcome = isHit ? await imageOrExplainedError(shot, scene, trial) : await judge(shot, scene, trial)
            guard isHit || !outcome.pass || clock.now >= end else {
                last = outcome
                continue
            }
            outcome.metrics["captures"] = captures
            outcome.metrics["removedDuringCapture"] = isHit ? 1 : 0
            if isHit { outcome.tally["removedDuringCapture"] = 1 }
            return outcome
        }
    }

    /// Once the display goes, a capture may end with an error that this explains, but not late and not
    /// with a wrong picture.
    private func imageOrExplainedError(_ shot: Shot, _ scene: Scene, _ trial: GateLog.Trial) async -> Outcome {
        if shot.milliseconds > 5500 {
            trial.fail(["milliseconds": shot.milliseconds])
            return Outcome(pass: false, metrics: ["milliseconds": shot.milliseconds], detail: numbers(shot.seen))
        }
        guard CaptureRules.isExplainedByRemoval(shot.seen.error) else { return await judge(shot, scene, trial) }
        return Outcome(metrics: ["explainedError": 1, "milliseconds": shot.milliseconds], detail: numbers(shot.seen))
    }

    private func withoutGrant(_ copy: String?) async throws {
        guard let copy, FileManager.default.fileExists(atPath: copy) else {
            throw Failure(description: "--copy APP is needed; run scripts/capture-without-grant")
        }
        let url = URL(filePath: copy)
        let scene = try await place(base)
        try await focus("A")
        try await repeated(1, key: "A") { trial in
            let output = (Run.runDirectory ?? NSTemporaryDirectory()) + "/without-grant-\(UUID().uuidString).json"
            let windows = Self.windowsOnScreen()
            let arguments = [
                "capture", "--without-grant", "--pid", "\(scene.window.pid)", "--window", "\(scene.window.windowID)",
                "--output", output,
            ]
            guard let copy = try? await AppLaunch.open(
                url, as: AppLaunch.driverWithoutGrant, arguments: arguments, activates: false)
            else {
                return self.harnessFailure(trial, "the copy did not start")
            }
            self.log.process(copy.pid, role: .app)
            Run.atExit { ProcessSignal.send(SIGKILL, to: .known(copy)) }
            guard await Self.exit(of: copy.pid, within: 12) else {
                return self.harnessFailure(trial, "the copy did not end")
            }
            // A prompt would come up a moment after the call.
            try? await Task.sleep(for: .milliseconds(1500))
            let new = Self.windowsOnScreen().subtracting(windows).count
            guard let data = FileManager.default.contents(atPath: output),
                  let report = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return self.harnessFailure(trial, "the copy wrote no report") }
            if report["granted"] as? Bool != false || report["launchedByLaunchServices"] as? Bool != true {
                self.untested.append("the copy has the grant or ran under another program")
                return Outcome(detail: report)
            }
            let calls = Double(report["callsIntoCaptureKit"] as? Int ?? -1)
            let isRefused = report["error"] as? String == "permissionMissing" && report["image"] == nil
            let metrics = ["refused": isRefused ? 1 : 0, "callsIntoCaptureKit": calls, "newWindows": Double(new)]
            let pass = isRefused && calls == 0 && new == 0
            if !pass { trial.fail(metrics) }
            return Outcome(pass: pass, metrics: metrics, detail: report)
        }
    }

    private func attached() async throws {
        // B goes to the pointer, because the pointer belongs to the person.
        let pointer = CGEvent(source: nil)?.location
        let under = try await displays().lazy.compactMap { display in
            pointer.flatMap { display.visible.contains($0) ? CaptureRules.placeOfB(under: $0, in: display.visible) : nil }
        }.first
        for (what, size) in [("sheet", CGSize(width: 640, height: 520)), ("popover", CGSize(width: 300, height: 200)),
                             ("menu", CGSize(width: 200, height: 120))] {
            let scene = try await place(under ?? base)
            try await focus("B")
            let mark = session.mark, before = Self.windowsOnScreen()
            try await ask("attach", [
                "win": "B", "what": what, "w": Double(size.width), "h": Double(size.height), "color": Self.attachedColor,
            ])
            guard await session.waitFor(from: mark, timeout: 3, { $0.kind == "attached" }) != nil else {
                untested.append(what)
                try await ask("detach", [:])
                continue
            }
            await settle()
            // A popover opens beside the content; the others lie over B.
            let isShown = {
                CaptureRules.isShown(
                    size, of: Int(self.session.pid), over: what == "popover" ? nil : scene.frame, in: Self.listedOnScreen(),
                    before: before)
            }
            let wanted = limit ?? 5
            await untilValid(wanted, what) {
                await self.run(variant: what, holds: ["attachedOnScreen": isShown()]) { trial in
                    // macOS dims the parent of a sheet. The sheet itself must not be in the picture.
                    var outcome = await self.expectImage(scene, trial, isDimmed: what == "sheet")
                    let isStillShown = isShown()
                    if isStillShown { outcome.tally[what] = 1 }
                    outcome.metrics["attachedOnScreen"] = isStillShown ? 1 : 0
                    let frame = await self.session.request(["cmd": "state"])
                        .flatMap { ($0.fields["frames"] as? [String: Any])?["B"] as? [String: Any] }.flatMap(Self.rect)
                    let isOver = CGEvent(source: nil).flatMap { event in frame.map { $0.contains(event.location) } } ?? false
                    outcome.metrics["cursorOverB"] = isOver ? 1 : 0
                    return outcome
                }
            }
            let shown = tally[what, default: 0]
            if shown < wanted { untested.append("\(what) on the screen in \(shown) of \(wanted) captures") }
            try await ask("detach", [:])
            await settle()
        }
        try await cursorOverB()
    }

    /// Five normal pictures with the resting pointer over B, and then the control.
    private func cursorOverB() async throws {
        func pointer() -> CGPoint? { CGEvent(source: nil)?.location }
        guard let at = pointer() else { return untested.append("the cursor over B: no pointer") }
        let scene = try await place(CaptureRules.placeOfB(aloneUnder: at)), wanted = limit ?? 5
        try await focus("B")
        await untilValid(wanted, "cursor") {
            await self.run(variant: "cursor", holds: ["cursorOverB": pointer() == at]) { trial in
                var outcome = await self.expectImage(scene, trial)
                let isOver = pointer() == at
                if isOver { outcome.tally["cursorOverB"] = 1 }
                outcome.metrics["cursorOverB"] = isOver ? 1 : 0
                return outcome
            }
        }
        let markers = scene.markers, spot = CGPoint(x: at.x - scene.frame.minX, y: at.y - scene.frame.minY)
        let (found, seen) = await probe.measureWithCursor(scene.window, count: { image in
            PictureCheck.read(image.data, scale: image.scale, markers: markers, forbidden: [])?.cursor(at: spot)
        }) { true }
        summary["cursorControl"] = ["foreignPixels": found ?? NSNull(), "error": seen.error.map { "\($0)" } ?? "none"] as [String: Any]
        let control = pointer() == at ? found : nil
        if let why = CaptureRules.whyCursorIsUntested(still: tally["cursorOverB", default: 0], wanted: wanted, control: control) {
            untested.append("the cursor over B: \(why)")
        }
    }

    private func whileTyping() async throws {
        let scene = try await place(base)
        try await focus("A")
        let keys = 3
        // The first picture of a process takes longer than the others, so its length does not count.
        try await requirePicture(scene)
        var last = try await requirePicture(scene)
        try await repeated(limit ?? 50, key: "A") { trial in
            let mark = self.session.mark
            // The last capture says how long this one will take: the keys go at 20, 40 and 60 percent.
            let pause = Duration.milliseconds(last.milliseconds * 0.2)
            async let capture = self.shoot(scene)
            var posted: [(from: UInt64, to: UInt64)] = []
            for index in 0..<keys {
                try? await Task.sleep(for: pause)
                let from = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
                guard self.input.key(SyntheticInput.letterKeys[index], to: self.session.pid) else {
                    return self.harnessFailure(trial, "cannot create a keyboard event")
                }
                posted.append((from, clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)))
            }
            let shot = await capture
            last = shot
            let inside = posted.filter { CaptureRules.isInside($0.from, $0.to, shot.startedNs, shot.endedNs) }.count
            var outcome = await self.judge(shot, scene, trial)
            if inside == keys { outcome.tally["hits"] = 1 }
            outcome.metrics["keysDuringCapture"] = Double(inside)
            var arrived = 0
            _ = await self.session.waitFor(from: mark, timeout: 2) { event in
                if event.kind == "event", event.string("at") == "app", event.string("type") == "keyDown",
                   event.string("win") == "A", event.bool("tagged") == true { arrived += 1 }
                return arrived >= keys
            }
            let during = self.session.events(since: mark)
            let received = during.filter {
                $0.kind == "event" && $0.string("at") == "app" && $0.string("type") == "keyDown" && $0.string("win") == "A"
                    && $0.bool("tagged") == true
            }.count
            let after = await self.session.request(["cmd": "state"])
            let facts: [String: Double] = [
                "lostKeys": Double(max(0, keys - received)), "keyChanges": Double(during.filter { $0.kind == "key" }.count),
                "activeChanges": Double(during.filter { $0.kind == "active" }.count),
                "orderChanged": (after?.fields["order"] as? [String])?.first == "A" ? 0 : 1,
            ]
            let missed = facts.filter { $0.value > 0 }
            if !missed.isEmpty {
                trial.fail(missed)
                outcome.pass = false
            }
            outcome.metrics.merge(facts) { $1 }
            return outcome
        }
        let hits = tally["hits", default: 0]
        if hits < 50 { untested.append("50 captures with every key inside; this batch has \(hits), add up the batches") }
    }

    // MARK: Trials

    private func expectImage(_ scene: Scene, _ trial: GateLog.Trial, isDimmed: Bool = false) async -> Outcome {
        await judge(await shoot(scene), scene, trial, isDimmed: isDimmed)
    }

    /// A case that expects a refusal is untested when a normal picture of the same window is refused too.
    @discardableResult
    private func requirePicture(_ scene: Scene) async throws -> Shot {
        let shot = await shoot(scene)
        guard shot.image != nil else {
            let reason = shot.seen.refusal?.rawValue ?? shot.seen.error.map { "\($0)" } ?? "none"
            throw Untested(what: "a normal picture before the refusal: \(reason)")
        }
        return shot
    }

    private func expectError(_ allowed: Set<CaptureError>, _ scene: Scene, _ trial: GateLog.Trial) async -> Outcome {
        judgeError(await shoot(scene), allowed, trial)
    }

    private func judgeError(_ shot: Shot, _ allowed: Set<CaptureError>, _ trial: GateLog.Trial) -> Outcome {
        let isExpected = shot.seen.error.map(allowed.contains) ?? false
        let metrics = ["expectedError": isExpected ? 1.0 : 0, "milliseconds": shot.milliseconds]
        if !isExpected { trial.fail(["expectedError": 0]) }
        return Outcome(pass: isExpected, metrics: metrics, detail: numbers(shot.seen))
    }

    /// Accepted wrong points must still show nothing but B: a marker away from its place is foreign, and any
    /// other pixel that B does not draw is alien.
    private func judge(
        _ shot: Shot, _ scene: Scene, _ trial: GateLog.Trial, acceptsWrongPoints: Bool = false,
        isDimmed: Bool = false
    ) async -> Outcome {
        guard let image = shot.image else {
            trial.fail(["image": 0])
            return Outcome(pass: false, metrics: ["image": 0, "milliseconds": shot.milliseconds], detail: numbers(shot.seen))
        }
        let colors = [Self.coverColor, Self.attachedColor].compactMap(Color.init(hex:))
        let reading = await Task.detached {
            PictureCheck.read(image.data, scale: image.scale, markers: scene.markers, forbidden: colors, isDimmed: isDimmed)
        }.value
        let distances = reading?.distances ?? []
        let found = distances.compactMap { $0 }
        var metrics: [String: Double] = [
            "image": 1, "markersFound": Double(found.count), "forbiddenPixels": Double(reading?.forbidden ?? -1),
            "foreignPixels": Double(reading?.foreign ?? -1), "alienPixels": Double(reading?.alien ?? -1), "scale": image.scale, "milliseconds": shot.milliseconds,
            "longSidePixels": Double(max(image.pixelWidth, image.pixelHeight)),
            "answerAgeMs": shot.seen.answerAge.map { $0 / .milliseconds(1) } ?? -1, "questions": Double(shot.seen.questions),
        ]
        if let worst = found.max() { metrics["worstMarkerPoints"] = worst }
        var missed: [String: Double] = [:]
        if found.count != 5 { missed["markersFound"] = Double(found.count) }
        if let worst = found.max(), worst > Self.markerLimit { missed["worstMarkerPoints"] = worst }
        let hasWrongPoints = !missed.isEmpty
        metrics["wrongPoints"] = hasWrongPoints ? 1 : 0
        let isAccepted = hasWrongPoints && acceptsWrongPoints
        if isAccepted { missed = [:] }
        for key in ["forbiddenPixels", isAccepted ? "alienPixels" : "foreignPixels"] where metrics[key] != 0 {
            missed[key] = metrics[key]
        }
        // A sheet dims it.
        let isOfB = isDimmed || reading.map { $0.background.isNear(scene.background, 24) } ?? false
        metrics["backgroundOfB"] = isOfB ? 1 : 0
        if !isOfB { missed["backgroundOfB"] = 0 }
        if !missed.isEmpty { trial.fail(missed) }
        if missed.isEmpty, !hasWrongPoints, let path = picture {
            picture = nil
            if !Run.create(image.data, at: path) { Run.say("cannot write the picture, or it exists already") }
        }
        var detail = numbers(shot.seen)
        if let strangers = reading?.strangers, !strangers.isEmpty { detail["forbidden"] = strangers.map(\.json) }
        if let box = reading?.foreignBox { detail["foreignBox"] = [box.left, box.top, box.right, box.bottom] }
        if let background = reading?.background { detail["background"] = background.hex }
        if found.count != 5, let centers = reading?.centers { detail["markerCenters"] = centers.map(\.hex) }
        return Outcome(pass: missed.isEmpty, metrics: metrics, detail: detail)
    }

    private func harnessFailure(_ trial: GateLog.Trial, _ reason: String) -> Outcome {
        trial.fail([:], detail: ["harness": reason])
        return Outcome(pass: false, detail: ["harness": reason])
    }

    /// `count` valid trials in a row, with `key` as the key window of the active target.
    private func repeated(
        _ count: Int, variant: String? = nil, holds: [String: Bool] = [:], key: String,
        _ act: @escaping (GateLog.Trial) async -> Outcome
    ) async throws {
        try await untilValid(count, variant ?? name) {
            guard let state = await session.request(["cmd": "state"]) else { throw Failure(description: "the target is gone") }
            let known = holds.merging([
                "targetActive": state.bool("active") == true, "\(key.lowercased())Key": state.string("key") == key,
                "bVisible": (state.fields["visible"] as? [String])?.contains("B") == true,
                "bInPlace": placed.map(isInPlace) ?? false,
            ]) { $1 }
            let isValid = await self.run(variant: variant, holds: known, act)
            if !isValid, known.values.contains(false) { try await self.focus(key) }
            return isValid
        }
    }

    /// Makes up to three more trials for those that another app interfered with. What is still missing
    /// then is untested.
    private func untilValid(_ count: Int, _ what: String, _ trial: () async throws -> Bool) async rethrows {
        var done = 0
        for _ in 0..<(count + 3) where done < count {
            if try await trial() { done += 1 }
        }
        if done < count { untested.append("\(what): \(done) of \(count) valid trials") }
    }

    @discardableResult
    private func run(
        variant: String?, holds: [String: Bool], _ act: (GateLog.Trial) async -> Outcome
    ) async -> Bool {
        guard !holds.values.contains(false) else {
            log.skip(sub: name, preconditions: holds, interference: session.interference(since: previousEnd), variant: variant)
            previousEnd = session.mark
            return false
        }
        let mark = session.mark
        let trial = log.start(sub: name, preconditions: holds, variant: variant)
        let outcome = await act(trial)
        let counts = trial.end(
            pass: outcome.pass, metrics: outcome.metrics, interference: session.interference(since: mark),
            detail: outcome.detail)
        previousEnd = mark
        if counts { tally.merge(outcome.tally, uniquingKeysWith: +) }
        // A miss is a miss, also when another app came forward meanwhile.
        if !outcome.pass, !outcome.isUndecided { failed += 1 }
        guard counts || !outcome.pass else { return false }
        valid += 1
        if outcome.pass { passed += 1 }
        return true
    }

    // MARK: Capture and target

    /// When each public sign that `window` closed is first seen: another frame or alpha in the list, no longer on
    /// screen, and the report of the app. It ends when the window is gone, or after 1.5 s.
    private func signsOfClose(_ window: WindowRef) -> Task<[String: UInt64], Never> {
        Task.detached { [catalog] in
            var seen: [String: UInt64] = [:], first: (frame: CGRect, alpha: Double)?
            let end = ContinuousClock.now + .milliseconds(1500)
            while seen["gone"] == nil, ContinuousClock.now < end {
                let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], window.windowID) as? [[CFString: Any]] ?? []
                let isReported = catalog.mayBeClosed(window), now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
                func note(_ name: String, _ isSeen: Bool) { if isSeen, seen[name] == nil { seen[name] = now } }
                note("reported", isReported)
                note("gone", list.first?[kCGWindowIsOnscreen] as? Bool != true)
                if let entry = list.first, let alpha = entry[kCGWindowAlpha] as? Double,
                   let frame = (entry[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }) {
                    note("frame", first.map { $0.frame != frame } ?? false)
                    note("alpha", first.map { $0.alpha != alpha } ?? false)
                    if first == nil { first = (frame, alpha) }
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            return seen
        }
    }

    private func difference(_ image: CapturedImage?, from normal: CapturedImage?) async -> (count: Int, box: [Int])? {
        guard let one = image?.data, let other = normal?.data else { return nil }
        return await Task.detached { PictureCheck.difference(one, from: other) }.value
    }

    private func decide(_ batch: CaptureRules.CloseBatch) {
        summary["ordinaryPictures"] = ["compared": batch.compared, "different": batch.different]
        guard batch.undecided > 0 else { return }
        failed += batch.failures
        if let why = batch.whyUntested { untested.append(why) }
        log.note("late pictures that only differ", detail: ["failed": batch.failures, "untested": batch.undecided - batch.failures])
    }

    private func shootWhileLeased(_ scene: Scene) async -> Shot {
        let task = Task { await shoot(scene) }
        capturing = task
        defer { capturing = nil }
        return await task.value
    }

    private func shoot(_ scene: Scene) async -> Shot {
        let start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        let (result, seen) = await probe.measuredCapture(scene.window) { true }
        let end = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        count(seen.error)
        return Shot(image: try? result.get(), seen: seen, startedNs: start, endedNs: end)
    }

    private func count(_ error: CaptureError?) {
        if let error { errors["\(error)", default: 0] += 1 }
    }

    /// Where the picture call lay within a capture, in milliseconds.
    private static func call(in shot: Shot) -> (offset: Double, length: Double)? {
        guard let start = shot.seen.pictureStart, let end = shot.seen.pictureEnd, start >= shot.startedNs else { return nil }
        return (Double(start - shot.startedNs) / 1e6, Double(end - start) / 1e6)
    }

    /// Numbers for the log; times only as lengths.
    private func numbers(_ seen: CaptureMeasurement) -> [String: Any] {
        func pair(_ size: CGSize?) -> Any { size.map { [Double($0.width), Double($0.height)] } ?? NSNull() }
        func four(_ rect: CGRect?) -> Any {
            rect.map { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] } ?? NSNull()
        }
        var length: Double?
        if let start = seen.pictureStart, let end = seen.pictureEnd { length = Double(end - start) / 1e6 }
        return [
            "error": seen.error.map { "\($0)" } ?? "none", "refusal": seen.refusal?.rawValue ?? "none",
            "windowSize": pair(seen.windowSize), "listedSize": pair(seen.listedSize), "contentSize": pair(seen.contentSize),
            "capturedSize": pair(seen.capturedSize), "askedPixels": pair(seen.askedPixels),
            "pixelsPerPoint": seen.pixelsPerPoint ?? NSNull(), "frameScreenRect": four(seen.frame?.screenRect),
            "frameContentRect": four(seen.frame?.contentRect), "frameContentScale": seen.frame?.contentScale ?? NSNull(),
            "frameScaleFactor": seen.frame?.scaleFactor ?? NSNull(), "frameStatus": seen.frame?.status ?? NSNull(),
            "frameKeys": seen.frame?.keys ?? NSNull(),
            "borderAlpha": seen.borderAlpha.map { $0.map { Int($0) } ?? -1 }, "callsIntoCaptureKit": seen.callsIntoCaptureKit,
            "pictureCallMs": length ?? NSNull(),
        ] as [String: Any]
    }

    @discardableResult
    private func ask(_ command: String, _ arguments: [String: Any]) async throws -> ProbeEvent {
        guard let reply = await session.request(arguments.merging(["cmd": command]) { $1 }) else {
            throw Failure(description: "\(command): no answer")
        }
        if let error = reply.string("error") { throw Failure(description: "\(command): \(error)") }
        return reply
    }

    private func focus(_ window: String) async throws {
        let state = try await ask("state", [:])
        if state.string("key") == window, state.bool("active") == true { return }
        let mark = session.mark
        try await ask("focus", ["win": window])
        _ = await session.waitFor(from: mark, timeout: 2) {
            $0.kind == "key" && $0.string("win") == window && $0.bool("isKey") == true
        }
        await settle()
    }

    /// Puts B there with its markers.
    private func place(_ frame: CGRect) async throws -> Scene {
        try await ask("frame", [
            "win": "B", "x": Double(frame.minX), "y": Double(frame.minY), "w": Double(frame.width), "h": Double(frame.height),
        ])
        let reply = try await ask("markers", ["win": "B", "on": true])
        guard let real = Self.rect(reply.fields), let number = reply.int("windowNumber") else {
            throw Failure(description: "markers: no frame")
        }
        guard CaptureRules.isSame(real, frame) else {
            throw Untested(what: "B at its place: wanted \(CaptureRules.text(frame)), has \(CaptureRules.text(real))")
        }
        let markers = (reply.fields["markers"] as? [[String: Any]] ?? []).compactMap { entry -> Marker? in
            guard let x = entry["x"] as? Double, let y = entry["y"] as? Double, let side = entry["side"] as? Double,
                  let color = (entry["color"] as? String).flatMap(Color.init(hex:)) else { return nil }
            return Marker(center: CGPoint(x: x, y: y), side: side, color: color)
        }
        guard markers.count == 5, let background = reply.string("background").flatMap(Color.init(hex:)) else {
            throw Failure(description: "B has no five markers, or no background")
        }
        await settle()
        let scene = Scene(
            window: WindowRef(pid: session.pid, windowID: UInt32(number)), frame: real, markers: markers,
            background: background)
        try await untilListed(scene)
        placed = scene
        return scene
    }

    private func displays() async throws -> [Display] {
        let entries = try await ask("screens", [:]).fields["screens"] as? [[String: Any]] ?? []
        return entries.compactMap { entry in
            guard let id = entry["id"] as? Int, let scale = entry["scale"] as? Double,
                  let frame = (entry["frame"] as? [String: Any]).flatMap(Self.rect),
                  let visible = (entry["visible"] as? [String: Any]).flatMap(Self.rect) else { return nil }
            return Display(id: id, frame: frame, visible: visible, scale: scale, isScaled: entry["scaled"] as? Bool)
        }
    }

    private func placeOfB(on display: Display) throws -> CGRect {
        guard let frame = CaptureRules.placeOfB(in: display.visible) else {
            let room = CaptureRules.room
            throw Untested(what: "room for B: needs \(room.width) x \(room.height), "
                + "the display shows \(CaptureRules.text(display.visible))")
        }
        return frame
    }

    /// The window server follows the app, and shows a window that opens in changing sizes.
    private func untilListed(_ scene: Scene) async throws {
        let end = clock.now + .seconds(2)
        while !isInPlace(scene) {
            guard clock.now < end else {
                let listed = Self.listedOnScreen().first { $0.number == Int(scene.window.windowID) }?.frame
                throw Untested(what: "B at its place: wanted \(CaptureRules.text(scene.frame)), the window server has "
                    + (listed.map(CaptureRules.text) ?? "no such window on screen"))
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// While a window closes, it is still listed and gets smaller.
    private func untilGone(_ window: WindowRef) async -> Bool {
        let end = clock.now + .seconds(2)
        while clock.now < end {
            let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[CFString: Any]] ?? []
            if !list.isEmpty, !list.contains(where: { $0[kCGWindowNumber] as? Int == Int(window.windowID) }) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// By the window server, not by what the target says.
    private func isInPlace(_ scene: Scene) -> Bool {
        Self.listedOnScreen().contains { window in
            window.number == Int(scene.window.windowID) && window.pid == Int(scene.window.pid)
                && CaptureRules.isSame(window.frame, scene.frame)
        }
    }

    /// The window server shows a change a little after AppKit made it.
    private func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

    private static func rect(_ fields: [String: Any]) -> CGRect? {
        guard let x = fields["x"] as? Double, let y = fields["y"] as? Double, let w = fields["w"] as? Double,
              let h = fields["h"] as? Double else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func listedOnScreen() -> [CaptureRules.ListedWindow] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] ?? []
        return list.compactMap(CaptureRules.ListedWindow.init)
    }

    private static func windowsOnScreen() -> Set<Int> { Set(listedOnScreen().map(\.number)) }

    private static func activeDisplays() -> Set<Int> {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success else { return [] }
        return Set(ids.prefix(Int(count)).map(Int.init))
    }

    private static func exit(of pid: pid_t, within seconds: Double) async -> Bool {
        await withCheckedContinuation { continuation in
            var isResumed = false
            let process = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            let timer = DispatchSource.makeTimerSource(queue: .main)
            let settle: (Bool) -> Void = { ended in
                guard !isResumed else { return }
                isResumed = true
                process.cancel()
                timer.cancel()
                continuation.resume(returning: ended)
            }
            process.setEventHandler { settle(true) }
            timer.setEventHandler { settle(false) }
            timer.schedule(deadline: .now() + seconds)
            process.resume()
            timer.resume()
            if ProcessSignal.isRunning(pid) == false { settle(true) }
        }
    }
}
