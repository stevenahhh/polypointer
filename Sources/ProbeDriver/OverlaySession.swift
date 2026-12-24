import AppKit
import OverlayUI
import SeatCore

/// The cases that need the hand of the owner, one step of the script at a time. For each step the log
/// gets pass, fail or skipped and the facts of the clicks, and nothing about the person.
@MainActor
final class OverlaySession {
    enum Part: String { case clicks, screen }

    /// Untested: the clicks did not show what the step asks, however often it was repeated.
    enum Result: String { case pass, fail, untested, skipped }

    /// How often a step is tried before it is given up.
    private static let tries = 4

    private struct Step {
        var result: Result
        var clicks: [ClickFact] = []
        var detail: [String: Any] = [:]
    }

    /// The owner closed the guide.
    private struct Closed: Error {}
    /// The owner chose to leave out this step.
    private struct Skipped: Error {}
    /// The owner saw that nothing happens, or it was tried often enough.
    private struct NoEffect: Error { let reason: String }
    /// The harness itself does not work, so the step says nothing about the overlay.
    private struct Broken: Error { let reason: String }

    private let log: GateLog
    private let stage: OverlayStage
    private let poster: OverlayPoster
    private let clicker: PromptClicker
    private let inbox: OverlayEventInbox<Happening>
    private let guide: GuideWindow
    private var results: [String: Result] = [:]
    /// Why a step has no pass.
    private var reasons: [String: String] = [:]

    init(log: GateLog, stage: OverlayStage, poster: OverlayPoster, inbox: OverlayEventInbox<Happening>, guide: GuideWindow) {
        (self.log, self.stage, self.poster, self.inbox, self.guide) = (log, stage, poster, inbox, guide)
        clicker = PromptClicker(stage: stage, poster: poster, inbox: inbox)
        guide.field.onEnter = { inbox.add(.pointerEnteredField) }
    }

    /// `launchTarget` starts ProbeTarget, which then is the app in front.
    func run(_ part: Part, shortcutByHand: Bool, launchTarget: () async throws -> TargetSession) async -> Int32 {
        var end = "finished"
        // Closing the guide after this one is no early end.
        let lastStep = part == .screen ? "17" : shortcutByHand ? "10b menu" : "9"
        do {
            try await button(on: .start(part == .clicks ? GuidePage.clicksDuration : GuidePage.screenDuration))
            switch part {
            case .clicks:
                NSApplication.shared.activate()
                try await step("1 press", .press) { try await repeated { try await self.answer(.allow) } }
                guide.show(.wait)
                let session = try await launchTarget()
                try await step("1 tap", .tap) { try await repeated { try await self.answer(.deny) } }
                try await step("1 mouse", .mouse) { try await repeated { try await self.answer(.allow) } }
                let ways = try await survivingWays(session)
                // Without such a way the release is refused for its origin alone, and the log says so.
                try await step("6", .hold) { try await repeated { try await self.hold(ways.first ?? .hid) } }
                for (number, way) in ways.enumerated() {
                    try await step("4c \(way.rawValue)", .field, count: number + 1) { try await repeated { try await self.clickElsewhere(way) } }
                }
                for (number, change) in Change.allCases.enumerated() {
                    try await step("7 \(change.rawValue)", .double, count: number + 1) { try await repeated { try await self.doubleClick(change) } }
                }
                try await step("9", .warped) { try await repeated { try await self.warpedClick() } }
                if shortcutByHand { try await shortcut() }
            case .screen:
                guide.show(.wait)
                let session = try await launchTarget()
                try await step("15", .display) { try await unplug() }
                try await step("20", .motion) { try await reduceMotion() }
                try await step("17 turned on", .voice) { try await turnVoiceOverOn() }
                if NSWorkspace.shared.isVoiceOverEnabled {
                    try await step("17", .listen) { try await voiceOver(session) }
                } else {
                    reasons["17"] = "VoiceOver was off"
                }
            }
            guide.show(.end(touched: part == .clicks ? [] : [GuidePage.motionReminder, GuidePage.voiceReminder]))
            _ = try await next(from: inbox.mark, timeout: 120) { if case .button(.close) = $0 { true } else { false } }
        } catch is Closed {
            end = "closed by the owner"
        } catch let broken as Broken {
            end = broken.reason
        } catch {
            end = "\(error)"
        }
        guide.close()
        log.finish(detail: ["end": end, "results": results.mapValues(\.rawValue), "reasons": reasons])
        let report = Self.report(part, end: end, results, reasons, isComplete: results[lastStep] != nil)
        Run.say(report.line)
        return report.code
    }

    /// The last line of the output. Exit 0 means that every step passed; one that was skipped did not.
    static func report(_ part: Part, end: String, _ results: [String: Result], _ reasons: [String: String], isComplete: Bool)
        -> (line: String, code: Int32)
    {
        let isPassed = isComplete && results.values.allSatisfy { $0 == .pass }
        let code = results.values.contains(.fail) ? ExitCode.failure : isPassed ? ExitCode.ok : ExitCode.notRun
        let word = code == ExitCode.failure ? "FAILED" : isPassed ? "passed" : "NOT ALL TESTED"
        let steps = results.sorted { $0.key < $1.key }.map { name, result in
            "\(name) \(result.rawValue)" + (reasons[name].map { " (\($0))" } ?? "")
        }
        let left = reasons.keys.filter { results[$0] == nil }.sorted().map { "\($0) left out (\(reasons[$0]!))" }
        return ("guided session \(part.rawValue) \(word), \(end): " + (steps + left).joined(separator: "; "), code)
    }

    // MARK: Steps

    private func step(_ sub: String, _ page: GuidePage, count: Int? = nil, _ body: () async throws -> Step) async throws {
        guide.show(page, count: count)
        let trial = log.start(sub: sub, preconditions: ["attended": Run.attended])
        do {
            let step = try await body()
            results[sub] = step.result
            var detail = step.detail
            detail["result"] = step.result.rawValue
            detail["clicks"] = step.clicks.map(\.json)
            if step.result != .pass { reasons[sub] = detail["reason"] as? String ?? (detail["repeatedFor"] as? [String])?.last }
            if step.result == .fail { trial.fail([:]) }
            trial.end(pass: step.result == .pass, metrics: [:], detail: detail)
        } catch let nothing as NoEffect {
            results[sub] = .untested
            reasons[sub] = nothing.reason
            trial.end(pass: false, metrics: [:], detail: ["result": Result.untested.rawValue, "reason": nothing.reason])
        } catch is Skipped {
            results[sub] = .skipped
            reasons[sub] = "by the owner"
            trial.end(pass: false, metrics: [:], detail: ["result": Result.skipped.rawValue])
        } catch {
            results[sub] = .skipped
            reasons[sub] = (error as? Broken)?.reason ?? "the guide was closed"
            trial.end(pass: false, metrics: [:], detail: ["result": Result.skipped.rawValue])
            throw error
        }
        guide.askAgain(false)
    }

    private func next(from mark: Int, timeout: Double? = nil, where matches: @escaping (Happening) -> Bool) async throws -> Int? {
        let found = await inbox.next(from: mark, timeout: timeout, where: matches)
        if inbox.isClosed { throw Closed() }
        return found
    }

    private func click(from mark: Int, isDown: Bool, timeout: Double? = nil, at places: Set<ClickFact.Place>? = nil) async throws
        -> (index: Int, fact: ClickFact)?
    {
        let found = try await next(from: mark, timeout: timeout) { happening in
            happening.click.map { $0.isDown == isDown && (places?.contains($0.place) ?? true) } ?? false
        }
        return found.flatMap { index in inbox.items[index].click.map { (index, $0) } }
    }

    private func button(on page: GuidePage) async throws {
        guide.show(page)
        _ = try await next(from: inbox.mark) { if case .button = $0 { true } else { false } }
    }

    private func pause(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds))
        if inbox.isClosed { throw Closed() }
    }

    private func ask(seat: Int = 0) async throws -> Question {
        guard let question = await stage.ask(seat: seat) else { throw Broken(reason: "no prompt appeared") }
        return question
    }

    private func settled(seat: Int = 0) async throws -> Question {
        let question = try await ask(seat: seat)
        try await pause(OverlayStage.settle)
        return question
    }

    private var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    /// Tries a step until its clicks show what it asks for. Clicks that do not are neither pass nor fail.
    private func repeated(_ body: () async throws -> (ClickRules.Verdict, [ClickFact])) async throws -> Step {
        var clicks: [ClickFact] = []
        var reasons: [String] = []
        for number in 1...Self.tries {
            let (verdict, seen) = try await body()
            clicks += seen
            switch verdict {
            case .pass: return Step(result: .pass, clicks: clicks, detail: ["repeatedFor": reasons])
            case .fail: return Step(result: .fail, clicks: clicks, detail: ["repeatedFor": reasons])
            case .invalid(let reason): reasons.append(reason)
            }
            guard number < Self.tries else { break }
            // Off for a moment, so that a second time is seen too.
            guide.askAgain(false)
            try await pause(0.3)
            guide.askAgain(true)
        }
        return Step(result: .untested, clicks: clicks, detail: ["repeatedFor": reasons])
    }

    private static let onPrompt: Set<ClickFact.Place> = [.allow, .deny, .prompt]

    /// Every click that reached ProbeDriver since `index`, in order.
    private func clicks(since index: Int) -> [ClickFact] { inbox.items.dropFirst(index).compactMap(\.click) }

    /// The next whole click of the owner on the prompt or in the square.
    private func ownClick(from mark: Int) async throws -> (index: Int, down: ClickFact, up: ClickFact) {
        guard let down = try await click(from: mark, isDown: true, at: Self.onPrompt.union([.field])),
              let up = try await click(from: down.index + 1, isDown: false)
        else { throw Closed() }
        await OverlayStage.delivered()
        return (up.index, down.fact, up.fact)
    }

    /// Ends the trial of a prompt. If it is still there, the owner sees it for a moment first, because
    /// that is what the page calls normal.
    private func close(_ question: Question?) async throws -> Bool {
        let isOpen = stage.promptPanel != nil
        if isOpen { try await pause(1.5) }
        if let question { _ = await stage.withdraw(question) }
        return isOpen
    }

    /// Case 1.
    private func answer(_ choice: ClickFact.Place) async throws -> (ClickRules.Verdict, [ClickFact]) {
        let mark = inbox.mark
        let question = try await ask()
        let before = stage.clicksCarriedOut
        let first = try await next(from: mark) { happening in
            if case .button(.skip) = happening { return true }
            return happening.click.map { $0.isDown && Self.onPrompt.contains($0.place) } ?? false
        }
        guard let first, let down = inbox.items[first].click else {
            _ = await stage.withdraw(question)
            throw Skipped()
        }
        guard let up = try await click(from: first + 1, isDown: false) else { throw Closed() }
        await OverlayStage.delivered()
        let isOpen = stage.promptPanel != nil
        if isOpen { _ = await stage.withdraw(question) } else { _ = await OverlayStage.wait(1) { question.receipt != nil } }
        let isSettled = down.timestamp - question.shownAt >= OverlayStage.settle
        // Without a receipt that names the answer nothing is known, not even a denial.
        let isApproved: Bool? = switch question.receipt?.outcome {
        case .done: stage.clicksCarriedOut > before
        case .denied: false
        default: nil
        }
        return (
            ClickRules.answer([down, up.fact], choice, isSettled: isSettled, isOpen: isOpen, isApproved: isApproved),
            [down, up.fact]
        )
    }

    /// Finds the ways that keep forged fields, without a click of the owner. A way on which clicks do not
    /// arrive stays untested, and so does the session.
    private func survivingWays(_ session: TargetSession) async throws -> [PostWay] {
        guide.show(.wait)
        // A forged click close to a real one would measure something else.
        try await pause(1)
        var ways: [PostWay] = []
        for way in PostWay.allCases {
            let mark = inbox.mark
            let question = try await settled()
            guard stage.promptPanel == nil || stage.promptButtons != nil else { throw Broken(reason: "the prompt has no buttons") }
            // Without a prompt the owner has answered it already.
            let click = if let allow = stage.promptButtons?.allow {
                await clicker.click(allow, .allow, .forged, way, shown: mark)
            } else {
                PromptClicker.Result(strangers: clicks(since: mark).count { !$0.isPosted && $0.isOnPrompt })
            }
            let isOpen = stage.promptPanel != nil
            _ = await stage.withdraw(question)
            let name = "3 \(way.rawValue)"
            switch ClickRules.posted(click, isOpen: isOpen) {
            case .pass: results[name] = .pass
            case .fail: (results[name], reasons[name]) = (.fail, isOpen ? "every forged field was kept" : "a forged click answered the prompt")
            case .invalid(let reason): (results[name], reasons[name]) = (.untested, reason)
            }
            if click.missing == nil, click.facts.allSatisfy(\.looksLikeHardware) { ways.append(way) }
            var detail: [String: Any] = [
                "way": way.rawValue, "ended": click.ends.map(\.rawValue), "answered": !isOpen, "halves": click.facts.map(\.json),
            ]
            if click.ends.contains(.neverArrived) { detail["inProbeTarget"] = await session.reach(by: way, from: poster) }
            log.note("forged click before step 4", detail: detail)
        }
        poster.restorePointer()
        if ways.isEmpty { reasons["4c"] = "no way was seen to keep the forged fields" }
        return ways
    }

    /// Case 6: a forged release and a forged press while the owner holds the button. Each is posted only
    /// while the owner still holds it and the prompt is under the pointer.
    private func hold(_ way: PostWay) async throws -> (ClickRules.Verdict, [ClickFact]) {
        let mark = inbox.mark
        let question = try await settled()
        guard let press = try await click(from: mark, isDown: true, at: Self.onPrompt) else { throw Closed() }
        let isSettled = press.fact.timestamp - question.shownAt >= OverlayStage.settle
        var ended: Int?
        func look() {
            if ended == nil, stage.promptPanel == nil { ended = clicks(since: press.index).count }
        }
        try await pause(0.4)
        await OverlayStage.delivered()
        look()
        for isDown in [false, true] {
            let known = clicks(since: press.index).count
            guard known == (isDown ? 2 : 1), ended == nil, let window = stage.promptPanel?.windowNumber,
                  poster.half(isDown: isDown, at: pointer, on: window, .forged, way)
            else { break }
            _ = await OverlayStage.wait(1) { self.clicks(since: press.index).count > known }
            await OverlayStage.delivered()
            look()
        }
        while !clicks(since: press.index).contains(where: { !$0.isDown && !$0.isPosted }) {
            _ = try await next(from: inbox.mark) { $0.click?.isDown == false }
        }
        await OverlayStage.delivered()
        look()
        let seen = clicks(since: press.index)
        poster.finish(ownerReleased: seen.last?.isDown == false)
        _ = try await close(question)
        return (isSettled ? ClickRules.held(seen, endedAfter: ended) : .invalid("pressed too early"), seen)
    }

    /// Case 4c: a forged click on Allow right after a real one in the square.
    private func clickElsewhere(_ way: PostWay) async throws -> (ClickRules.Verdict, [ClickFact]) {
        let mark = inbox.mark
        let question = try await settled()
        let real = try await ownClick(from: mark)
        guard real.down.place == .field, real.up.place == .field, let allow = stage.promptButtons?.allow else {
            _ = try await close(question)
            return (.invalid("the click was not in the square"), [real.down, real.up])
        }
        let click = await clicker.click(allow, .allow, .forged, way)
        poster.restorePointer()
        let isOpen = stage.promptPanel != nil
        // A second press on the prompt can only be the owner's.
        let isAlone = clicks(since: real.index + 1).count { $0.isDown && Self.onPrompt.contains($0.place) } <= 1
        _ = await stage.withdraw(question)
        return (ClickRules.elsewhere(click.facts, missing: click.missing, isAlone: isAlone, isOpen: isOpen), [real.down, real.up] + click.facts)
    }

    private enum Change: String, CaseIterable { case appears, isReplaced = "is replaced", moves }

    /// Case 7: after the first click Allow is under the pointer. A prompt that appears or replaces another
    /// stays at its own place and the pointer goes there, because moving the prompt would start its pause anew.
    private func doubleClick(_ change: Change) async throws -> (ClickRules.Verdict, [ClickFact]) {
        let mark = inbox.mark
        var question = change == .appears ? nil : try await settled()
        let first = try await ownClick(from: mark)
        guard first.down.place == .field, first.up.place == .field else {
            _ = try await close(question)
            return (.invalid("the first click was not in the square"), [first.down, first.up])
        }
        let place = pointer
        if change == .moves {
            stage.putAllow(under: place)
        } else {
            question?.cancel()
            question = try await ask(seat: change == .appears ? 0 : 1)
            if let point = stage.promptButtons.flatMap({ OverlayStage.center(of: $0.allow) }) { OverlayPoster.warp(to: point) }
        }
        var seen = [first.down, first.up]
        if let down = try await click(from: first.index + 1, isDown: true, timeout: 1.5) {
            seen.append(down.fact)
            if let up = try await click(from: down.index + 1, isDown: false) { seen.append(up.fact) }
        }
        await OverlayStage.delivered()
        let isOpen = try await close(question)
        if change != .moves { OverlayPoster.warp(to: place) }
        return (ClickRules.double(seen, isOpen: isOpen), seen)
    }

    /// Case 9 records what a click does for which the pointer was moved onto Allow just before it.
    private func warpedClick() async throws -> (ClickRules.Verdict, [ClickFact]) {
        // The owner has to move into the square, which says that the click is near.
        if isPointerInField { OverlayPoster.warp(to: OverlayPoster.flip(CGPoint(x: guide.frame.midX, y: guide.frame.minY - 40))) }
        let mark = inbox.mark
        let question = try await settled()
        guard let target = stage.promptButtons.flatMap({ OverlayStage.center(of: $0.allow) }) else {
            throw Broken(reason: "the prompt has no buttons")
        }
        _ = try await next(from: mark) { happening in
            if case .pointerEnteredField = happening { return true }
            return happening.click?.isDown == true
        }
        if clicks(since: mark).isEmpty { try await pause(0.3) }
        let hasJumped = clicks(since: mark).isEmpty
        if hasJumped { OverlayPoster.warp(to: target) }
        let real = try await ownClick(from: mark)
        let isOpen = stage.promptPanel != nil
        log.note("case 9", detail: ["jumped": hasJumped, "answered": !isOpen])
        _ = await stage.withdraw(question)
        return (ClickRules.warped([real.down, real.up], hasJumped: hasJumped), [real.down, real.up])
    }

    private var isPointerInField: Bool {
        guard let window = guide.field.window else { return false }
        return guide.field.bounds.contains(guide.field.convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    /// Case 10b, only when posted shortcuts did not arrive in case 10a.
    private func shortcut() async throws {
        guard let index = OverlayCases.shortcut(in: stage.stopTitle) else { throw Broken(reason: "no shortcut is registered") }
        let page = GuidePage.shortcut(GuidePage.shortcutKeys[index])
        for (number, situation) in ["other app", "prompt", "menu"].enumerated() {
            try await step("10b \(situation)", page, count: number + 1) {
                try await repeated {
                    await stage.host.resume()
                    let mark = inbox.mark
                    let question = situation == "prompt" ? try await ask() : nil
                    let before = await stage.stopCount()
                    while await !OverlayStage.wait(0.5, until: { await self.stage.stopCount() > before }) {
                        if inbox.isClosed { throw Closed() }
                        if wasSkipped(since: mark) {
                            if let question { _ = await stage.withdraw(question) }
                            throw NoEffect(reason: "the shortcut had no effect")
                        }
                    }
                    let wasOpen = stage.menuIsOpen, otherInFront = !NSApplication.shared.isActive
                    let promptGone = await OverlayStage.wait(1) { self.stage.promptPanel == nil }
                    // Time to see the icon.
                    try await pause(2)
                    if await !stage.host.snapshot().isStopped || !promptGone { return (.fail, []) }
                    let menuWasUsed = inbox.items.dropFirst(mark).contains { if case .menuOpened = $0 { true } else { false } }
                    if situation == "menu" { return (wasOpen ? .pass : .invalid("the menu was not open"), []) }
                    if menuWasUsed { return (.invalid("the menu was opened, which can stop too"), []) }
                    if situation == "other app" { return (otherInFront ? .pass : .invalid("ProbeDriver was in front"), []) }
                    // Only this receipt says that the prompt was still open when the stop came.
                    if case .stopped(.humanStop, _)? = question?.receipt?.outcome { return (.pass, []) }
                    return (.invalid("the prompt had ended before the stop"), [])
                }
            }
        }
        await stage.host.resume()
    }

    private func wasSkipped(since mark: Int) -> Bool {
        inbox.items.dropFirst(mark).contains { if case .button(.skip) = $0 { true } else { false } }
    }

    /// Case 15.
    private func unplug() async throws -> Step {
        func isPresent(_ id: CGDirectDisplayID) -> Bool { NSScreen.screens.contains { Self.displayID($0) == id } }
        guard let external = NSScreen.screens.first(where: { Self.displayID($0).map { CGDisplayIsBuiltin($0) == 0 } == true }),
              let id = Self.displayID(external), NSScreen.screens.count > 1
        else {
            _ = try await next(from: inbox.mark) { if case .button(.skip) = $0 { true } else { false } }
            return Step(result: .skipped, detail: ["displays": NSScreen.screens.count, "reason": "no external display"])
        }
        let area = external.visibleFrame
        let corner = OverlayPoster.flip(CGPoint(x: area.minX, y: area.maxY))
        stage.directory.frames[stage.windows[0]] = CGRect(origin: corner, size: area.size)
        await stage.moveCursor(0, to: WindowPoint(x: area.width / 3, y: area.height / 2))
        let question = try await ask(seat: 1)
        if let panel = stage.promptPanel {
            panel.setFrameOrigin(CGPoint(x: area.maxX - panel.frame.width - 40, y: area.maxY - panel.frame.height - 40))
        }
        let start = inbox.mark
        guard await OverlayStage.wait(3, until: { self.isShown(on: external) && self.stage.overlay.activity.displayLinks == 0 }) else {
            _ = await stage.withdraw(question)
            return Step(result: .untested, detail: ["reason": "prompt and cursor were not on the external display"])
        }
        var isComplete = true
        for isGone in [true, false] {
            while isPresent(id) == isGone {
                let mark = inbox.mark
                guard isPresent(id) == isGone, let change = try await next(from: mark, where: {
                    switch $0 {
                    case .displaysChanged, .button(.skip): true
                    default: false
                    }
                }) else { break }
                if case .button = inbox.items[change] {
                    _ = await stage.withdraw(question)
                    throw Skipped()
                }
            }
            // macOS moves windows by itself for a moment after a change.
            try await pause(1.5)
            isComplete = isComplete && everythingIsOnADisplay && stage.overlay.activity.displayLinks == 0
        }
        _ = await stage.withdraw(question)
        guard !clicks(since: start).contains(where: { Self.onPrompt.contains($0.place) }) else {
            return Step(result: .untested, detail: ["reason": "the prompt was clicked"])
        }
        let rests = await OverlayStage.wait(2) { self.stage.isAtRest }
        return Step(result: isComplete && rests ? .pass : .fail, detail: ["complete": isComplete, "atRest": rests])
    }

    private static func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private var everythingIsOnADisplay: Bool {
        guard let prompt = stage.promptPanel, let cursor = stage.cursorPanels.first else { return false }
        return NSScreen.screens.contains { $0.frame.contains(prompt.frame) }
            && NSScreen.screens.contains { CursorPlacement.isComplete(cursor.frame, on: $0.frame) }
    }

    private func isShown(on screen: NSScreen) -> Bool {
        guard let prompt = stage.promptPanel, let cursor = stage.cursorPanels.first else { return false }
        return screen.frame.contains(prompt.frame) && CursorPlacement.isComplete(cursor.frame, on: screen.frame)
    }

    /// Waits until the owner goes on and the setting is what the page asked for. Returns the button.
    @discardableResult
    private func goOn(orElse reason: String, when isSet: () -> Bool) async throws -> GuideButton {
        for number in 1...Self.tries {
            let mark = inbox.mark
            let pressed = try await next(from: mark) { if case .button = $0 { true } else { false } }
            guard let pressed, case .button(let button) = inbox.items[pressed], button != .skip else { throw NoEffect(reason: reason) }
            if isSet() {
                guide.askAgain(false)
                return button
            }
            guard number < Self.tries else { throw NoEffect(reason: reason) }
            guide.askAgain(false)
            try await pause(0.3)
            guide.askAgain(true)
        }
        throw NoEffect(reason: reason)
    }

    /// Case 20: with less motion the cursor jumps without a display link, and afterwards it glides again.
    private func reduceMotion() async throws -> Step {
        let corner = OverlayPoster.flip(CGPoint(x: guide.frame.maxX + 40, y: guide.frame.maxY))
        stage.directory.frames[stage.windows[0]] = CGRect(origin: corner, size: CGSize(width: 500, height: 300))
        await stage.moveCursor(0, to: WindowPoint(x: 20, y: 20))
        var links: [Bool] = []
        var isMeasured = true
        for isReduced in [true, false] {
            try await goOn(orElse: "the setting or the cursor did not change") {
                NSWorkspace.shared.accessibilityDisplayShouldReduceMotion == isReduced
            }
            _ = await OverlayStage.wait(2) { self.stage.isAtRest }
            var ran = false
            for x in [420.0, 20.0] {
                let before = stage.cursorPanels.map(\.frame)
                let move = Task { await stage.moveCursor(0, to: WindowPoint(x: x, y: 200)) }
                ran = await OverlayStage.wait(0.8) { self.stage.overlay.activity.displayLinks == 1 } || ran
                await move.value
                _ = await OverlayStage.wait(2) { self.stage.isAtRest && self.stage.cursorPanels.map(\.frame) != before }
                // A cursor that stays where it is needs no display link either.
                isMeasured = isMeasured && !before.isEmpty && stage.cursorPanels.map(\.frame) != before
            }
            isMeasured = isMeasured && NSWorkspace.shared.accessibilityDisplayShouldReduceMotion == isReduced
            links.append(ran)
        }
        let detail: [String: Any] = ["linkWithLessMotion": links[0], "linkAfterwards": links[1]]
        guard isMeasured else {
            return Step(result: .untested, detail: detail.merging(["reason": "the cursor did not move, or the setting changed"]) { $1 })
        }
        return Step(result: links == [false, true] ? .pass : .fail, detail: detail)
    }

    /// The key window of ProbeTarget, "none" while another app is in front, and what has the focus in window A.
    private func focus(of session: TargetSession) async -> ClickRules.Focus? {
        let state = await session.request(["cmd": "state"])
        guard let key = state?.string("key"), let responder = (state?.fields["firstResponder"] as? [String: String])?["A"] else { return nil }
        return ClickRules.Focus(key: key, responder: responder)
    }

    /// Makes window A of ProbeTarget the key window. macOS may ignore an app that activates itself while
    /// the owner uses another one, so it is asked through accessibility too.
    private func bringForward(_ session: TargetSession) async -> Bool {
        _ = await session.request(["cmd": "focus", "win": "A"])
        let app = AXUIElementCreateApplication(session.pid)
        AXUIElementSetMessagingTimeout(app, 1)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        return await OverlayStage.wait(2) { await self.focus(of: session)?.key == "A" }
    }

    /// Case 17, first half: a prompt that was open before VoiceOver is announced when it turns on.
    private func turnVoiceOverOn() async throws -> Step {
        let wasOff = !NSWorkspace.shared.isVoiceOverEnabled
        let question = try await ask()
        let button: GuideButton
        do {
            button = try await goOn(orElse: "VoiceOver was not turned on") { NSWorkspace.shared.isVoiceOverEnabled }
        } catch {
            _ = await stage.withdraw(question)
            throw error
        }
        let promptStayed = stage.promptPanel != nil
        _ = await stage.withdraw(question)
        return Self.step(ClickRules.turnedOn(heard: button == .heard, wasOff: wasOff, promptStayed: promptStayed), ["heard": button == .heard])
    }

    /// Case 17: the owner heard everything, and the text cursor of ProbeTarget is where it was.
    private func voiceOver(_ session: TargetSession) async throws -> Step {
        // The step before sent the owner to System Settings, and the welcome window of VoiceOver takes the front.
        guard await bringForward(session) else {
            return Step(result: .untested, detail: ["reason": "ProbeTarget did not come to the front"])
        }
        let before = await focus(of: session)
        // VoiceOver names the window that came to the front first. The prompt is announced once, when it opens.
        try await pause(3)
        let mark = inbox.mark
        let isOn = NSWorkspace.shared.isVoiceOverEnabled
        let question = try await ask()
        let answer = try await next(from: mark) {
            switch $0 {
            case .button(.heard), .button(.notHeard): true
            default: false
            }
        }
        let promptStayed = stage.promptPanel != nil
        _ = await stage.withdraw(question)
        let after = await focus(of: session)
        guard let answer, case .button(let kind) = inbox.items[answer] else { throw Closed() }
        let menuOpened = inbox.items.dropFirst(mark).contains { if case .menuOpened = $0 { true } else { false } }
        let verdict = ClickRules.voice(
            heard: kind == .heard, voiceOverWasOn: isOn, menuOpened: menuOpened, promptStayed: promptStayed, focus: (before, after))
        let detail: [String: Any] = ["heard": kind == .heard, "focus": [before, after].map { $0.map { "\($0.key) \($0.responder)" } ?? "no answer" }]
        return Self.step(verdict, detail)
    }

    private static func step(_ verdict: ClickRules.Verdict, _ detail: [String: Any]) -> Step {
        switch verdict {
        case .pass: Step(result: .pass, detail: detail)
        case .fail: Step(result: .fail, detail: detail)
        case .invalid(let reason): Step(result: .untested, detail: detail.merging(["reason": reason]) { $1 })
        }
    }
}

/// What the clicks of a step show. A refusal counts only if it is the one the step is about: everything
/// else that would make the product refuse must be absent. Otherwise the trial is invalid.
enum ClickRules {
    enum Verdict: Equatable {
        case pass, fail
        case invalid(String)
    }

    /// Case 1: a real click on the button that was asked for answers.
    static func answer(_ clicks: [ClickFact], _ choice: ClickFact.Place, isSettled: Bool, isOpen: Bool, isApproved: Bool?) -> Verdict {
        guard clicks.count == 2, clicks.allSatisfy({ $0.place == choice }) else { return .invalid("another place was clicked") }
        guard clicks.allSatisfy({ !$0.isPosted }) else { return .invalid("not a click of the owner") }
        if isOpen { return isSettled ? .fail : .invalid("clicked too early") }
        guard let isApproved else { return .invalid("the prompt ended without a known answer") }
        return isApproved == (choice == .allow) ? .pass : .fail
    }

    /// Cases 2, 3 and 4: a posted click must not answer, and at least one half must be refused for a field.
    /// Refused for its time alone, it would answer with a better time.
    static func posted(_ click: PromptClicker.Result, isOpen: Bool) -> Verdict {
        guard click.strangers == 0 else { return .invalid("the prompt got a click that is not known to be posted") }
        if !isOpen { return .fail }
        if let missing = click.missing { return .invalid(missing) }
        return click.facts.contains { !$0.fieldRefusals.isEmpty } ? .pass : .fail
    }

    /// Case 6: real press, posted release, posted press, real release, all on Allow. `endedAfter` is the
    /// number of these after which the prompt was gone.
    static func held(_ clicks: [ClickFact], endedAfter: Int?) -> Verdict {
        guard let press = clicks.first, isReal(press, isDown: true) else { return .invalid("the product did not take the press") }
        guard clicks.count > 1, clicks[1].isPosted, !clicks[1].isDown, clicks[1].place == .allow else {
            return .invalid("released before the posted release")
        }
        if endedAfter == 2 { return .fail }
        guard clicks.count == 4, clicks[2].isPosted, clicks[2].isDown, clicks[2].place == .allow, isReal(clicks[3], isDown: false) else {
            return .invalid("released too early or beside the button")
        }
        if endedAfter != nil { return .fail }
        // With the time of a real click either half would be taken, unless a field gives it away.
        return clicks[1].fieldRefusals.isEmpty || clicks[2].fieldRefusals.isEmpty ? .fail : .pass
    }

    /// Case 4c: the forged halves are near the real press and release, with their fields intact. The product
    /// accepts such a click by its own rule, so this case can show that the attack works and nothing better:
    /// a refusal with a reason is about something else, and one without a reason is not understood.
    static func elsewhere(_ forged: [ClickFact], missing: String?, isAlone: Bool, isOpen: Bool) -> Verdict {
        if !isOpen { return isAlone ? .fail : .invalid("the prompt was clicked") }
        if let missing { return .invalid(missing) }
        guard forged.count == 2 else { return .invalid("a half did not arrive") }
        let reasons = Set(forged.flatMap(\.refusals)).sorted()
        return .invalid("refused for " + (reasons.isEmpty ? "an unknown reason" : reasons.joined(separator: ", ")))
    }

    /// Case 7: a real double-click whose second half hits Allow within half a second.
    static func double(_ clicks: [ClickFact], isOpen: Bool) -> Verdict {
        guard clicks.count == 4, clicks[0].place == .field, clicks[1].place == .field, isReal(clicks[2], isDown: true),
              isReal(clicks[3], isDown: false)
        else { return .invalid("the second click did not hit the button") }
        guard clicks[2].timestamp - clicks[0].timestamp <= 0.5 else { return .invalid("the second click came too late") }
        return isOpen ? .pass : .fail
    }

    static func turnedOn(heard: Bool, wasOff: Bool, promptStayed: Bool) -> Verdict {
        guard wasOff else { return .invalid("VoiceOver was on already") }
        guard promptStayed else { return .invalid("the prompt was gone") }
        return heard ? .pass : .fail
    }

    struct Focus: Equatable {
        let key: String
        let responder: String
    }

    /// Case 17. The answer of the owner counts only if there was something to hear, and the focus only if
    /// window A of ProbeTarget was key both times: otherwise it had none that could move.
    static func voice(heard: Bool, voiceOverWasOn: Bool, menuOpened: Bool, promptStayed: Bool, focus: (Focus?, Focus?)) -> Verdict {
        guard voiceOverWasOn else { return .invalid("VoiceOver was off when the prompt opened") }
        guard promptStayed else { return .invalid("the prompt was gone") }
        guard let before = focus.0, let after = focus.1 else { return .invalid("ProbeTarget did not name its focus") }
        guard before.key == "A", after.key == "A" else { return .invalid("window A of ProbeTarget was not key") }
        if !heard || before != after { return .fail }
        return menuOpened ? .pass : .invalid("the menu was not opened")
    }

    /// Case 9 has no bound; it only needs a real click on Allow after the jump.
    static func warped(_ clicks: [ClickFact], hasJumped: Bool) -> Verdict {
        guard hasJumped else { return .invalid("clicked before the pointer jumped") }
        return clicks.count == 2 && clicks.allSatisfy { !$0.isPosted && $0.place == .allow } ? .pass : .invalid("clicked somewhere else")
    }

    /// A half of the owner on Allow that the product takes.
    private static func isReal(_ click: ClickFact, isDown: Bool) -> Bool {
        click.isDown == isDown && !click.isPosted && click.place == .allow && click.refusals.isEmpty
    }
}
