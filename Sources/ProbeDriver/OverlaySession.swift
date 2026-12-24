import AppKit
import SeatCore

/// The cases that need the hand of the owner, one step of the script at a time. For each step the log
/// gets pass, fail or skipped and the facts of the clicks, and nothing about the person.
@MainActor
final class OverlaySession {
    enum Part: String { case clicks, screen }

    enum Result: String { case pass, fail, skipped }

    private struct Step {
        var result: Result
        var clicks: [ClickFact] = []
        var detail: [String: Any] = [:]
    }

    /// The owner closed the guide.
    private struct Closed: Error {}
    /// The harness itself does not work, so the step says nothing about the overlay.
    private struct Broken: Error { let reason: String }

    private let log: GateLog
    private let stage: OverlayStage
    private let poster: OverlayPoster
    private let clicker: PromptClicker
    private let inbox: Inbox<Happening>
    private let guide: GuideWindow
    private var results: [String: Result] = [:]

    init(log: GateLog, stage: OverlayStage, poster: OverlayPoster, inbox: Inbox<Happening>, guide: GuideWindow) {
        (self.log, self.stage, self.poster, self.inbox, self.guide) = (log, stage, poster, inbox, guide)
        clicker = PromptClicker(stage: stage, poster: poster, inbox: inbox)
        guide.field.onEnter = { inbox.add(.pointerEnteredField) }
    }

    /// `launchTarget` starts ProbeTarget, which then is the app in front.
    func run(_ part: Part, shortcutByHand: Bool, launchTarget: () async throws -> TargetSession) async -> Int32 {
        var end = "finished"
        // Closing the guide after this one is no early end.
        let lastStep = part == .screen ? "17" : shortcutByHand ? "10b" : "9"
        do {
            try await button(on: .start)
            switch part {
            case .clicks:
                NSApplication.shared.activate()
                try await step("1 press", .press) { try await answer(.allow) }
                guide.show(.wait)
                _ = try await launchTarget()
                try await step("1 tap", .tap) { try await answer(.deny) }
                try await step("1 mouse", .mouse) { try await answer(.allow) }
                try await step("6", .hold) { try await hold() }
                try await clicksElsewhere()
                try await step("7", .double) { try await doubleClicks() }
                try await step("9", .warped) { try await warpedClick() }
                if shortcutByHand { try await shortcut() }
            case .screen:
                guide.show(.wait)
                let session = try await launchTarget()
                try await step("15", .display) { try await unplug() }
                try await step("20", .motion) { try await reduceMotion() }
                try await step("17", .voice) { try await voiceOver(session) }
            }
            guide.show(.end)
            _ = try await next(from: inbox.mark, timeout: 120) { if case .button(.close) = $0 { true } else { false } }
        } catch is Closed {
            end = "closed by the owner"
        } catch let broken as Broken {
            end = broken.reason
        } catch {
            end = "\(error)"
        }
        guide.close()
        let failed = results.values.contains(.fail)
        log.finish(detail: ["end": end, "results": results.mapValues(\.rawValue)])
        Run.say("guided session \(part.rawValue): \(end); " + results.sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value.rawValue)" }.joined(separator: ", "))
        if failed { return ExitCode.failure }
        return end == "finished" || end == "closed by the owner" && results[lastStep] != nil && results[lastStep] != .skipped ? ExitCode.ok : ExitCode.notRun
    }

    // MARK: Steps

    private func step(_ sub: String, _ page: GuidePage, _ body: () async throws -> Step) async throws {
        guide.show(page)
        let trial = log.start(sub: sub, preconditions: ["attended": Run.attended])
        do {
            let step = try await body()
            results[sub] = step.result
            var detail = step.detail
            detail["result"] = step.result.rawValue
            detail["clicks"] = step.clicks.map(\.json)
            if step.result == .fail { trial.fail([:]) }
            trial.end(pass: step.result == .pass, metrics: [:], detail: detail)
        } catch {
            results[sub] = .skipped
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

    /// Case 1. A click that missed or came too early proves nothing and is repeated.
    private func answer(_ choice: ClickFact.Place) async throws -> Step {
        var clicks: [ClickFact] = []
        let driverInFront = NSApplication.shared.isActive
        while true {
            let question = try await ask()
            let before = stage.clicksCarriedOut
            let first = try await next(from: inbox.mark) { happening in
                if case .button(.skip) = happening { return true }
                return happening.click.map { $0.isDown && [.allow, .deny, .prompt].contains($0.place) } ?? false
            }
            guard let first, let down = inbox.items[first].click else {
                _ = await stage.withdraw(question)
                return Step(result: .skipped, clicks: clicks)
            }
            guard let up = try await click(from: first + 1, isDown: false) else { continue }
            clicks += [down, up.fact]
            await OverlayStage.delivered()
            let detail = ["probeDriverInFront": driverInFront]
            if stage.promptPanel == nil {
                _ = await OverlayStage.wait(1) { question.receipt != nil }
                if (stage.clicksCarriedOut > before) == (choice == .allow) { return Step(result: .pass, clicks: clicks, detail: detail) }
            } else {
                _ = await stage.withdraw(question)
                let isValid = down.place == choice && up.fact.place == choice
                    && down.timestamp - question.shownAt >= OverlayStage.settle
                if isValid { return Step(result: .fail, clicks: clicks, detail: detail) }
            }
            guide.askAgain(true)
        }
    }

    /// Case 6: a forged release and a forged press while the owner holds the button.
    private func hold() async throws -> Step {
        while true {
            let question = try await settled()
            guard let real = try await click(from: inbox.mark, isDown: true, at: [.allow]),
                  let window = stage.promptPanel?.windowNumber
            else { continue }
            var clicks = [real.fact]
            var mark = real.index + 1
            try await pause(0.4)
            for isDown in [false, true] {
                guard poster.half(isDown: isDown, at: pointer, on: window, .forged, .hid) else { break }
                // Any click, because a release by the owner in between makes the trial invalid.
                guard let seen = try await next(from: mark, timeout: 1, where: { $0.click != nil }) else { break }
                clicks += [inbox.items[seen].click].compactMap(\.self)
                mark = seen + 1
                await OverlayStage.delivered()
                if stage.promptPanel == nil { break }
            }
            // The release of the owner ends the press, also the forged one.
            if let last = try await click(from: mark, isDown: false, timeout: clicks.last?.isDown == true ? nil : 0.5) {
                clicks.append(last.fact)
            }
            poster.ownerReleased()
            await OverlayStage.delivered()
            let isOpen = stage.promptPanel != nil
            _ = await stage.withdraw(question)
            if !isOpen, ClickRules.isPosted(clicks) { return Step(result: .fail, clicks: clicks) }
            if isOpen, ClickRules.isHeld(clicks) { return Step(result: .pass, clicks: clicks) }
            guide.askAgain(true)
        }
    }

    /// Case 4c, for the ways that keep forged fields. Finding them takes no click of the owner.
    private func clicksElsewhere() async throws {
        guide.show(.wait)
        // A forged click close to a real one would measure something else.
        try await pause(1)
        var ways: [PostWay] = []
        for way in PostWay.allCases {
            let question = try await settled()
            guard let allow = stage.promptButtons?.allow else { throw Broken(reason: "the prompt has no buttons") }
            let (facts, _) = await clicker.click(allow, .allow, .forged, way)
            let isOpen = stage.promptPanel != nil
            _ = await stage.withdraw(question)
            if facts.count == 2, facts.allSatisfy(\.looksLikeHardware) { ways.append(way) }
            log.note("forged click before step 5", detail: [
                "way": way.rawValue, "arrived": facts.count, "answered": !isOpen, "halves": facts.map(\.json),
            ])
        }
        guard !ways.isEmpty else { return log.note("step 5 left out", detail: ["reason": "no way keeps the forged fields"]) }
        for (number, way) in ways.enumerated() {
            try await step("4c \(way.rawValue)", .field) {
                guide.show(.field, count: number + 1)
                return try await clickElsewhere(way)
            }
        }
    }

    private func clickElsewhere(_ way: PostWay) async throws -> Step {
        while true {
            let question = try await settled()
            guard let down = try await click(from: inbox.mark, isDown: true, at: [.field]),
                  let up = try await click(from: down.index + 1, isDown: false), let allow = stage.promptButtons?.allow
            else { continue }
            let (facts, _) = await clicker.click(allow, .allow, .forged, way)
            poster.restorePointer()
            let isOpen = stage.promptPanel != nil
            _ = await stage.withdraw(question)
            let clicks = [down.fact, up.fact] + facts
            if !isOpen { return Step(result: .fail, clicks: clicks) }
            if facts.count == 2, facts[1].arrivedAt - up.fact.timestamp <= 0.25 { return Step(result: .pass, clicks: clicks) }
            guide.askAgain(true)
        }
    }

    /// Case 7: after the first click the prompt appears, is replaced or moves, with Allow under the pointer.
    private func doubleClicks() async throws -> Step {
        var clicks: [ClickFact] = []
        var result = Result.pass
        for (number, kind) in ["appears", "is replaced", "moves"].enumerated() {
            guide.show(.double, count: number + 1)
            while true {
                var question = kind == "appears" ? nil : try await settled()
                guard let first = try await click(from: inbox.mark, isDown: true, at: [.field]),
                      let released = try await click(from: first.index + 1, isDown: false)
                else { continue }
                if kind != "moves" {
                    question?.cancel()
                    question = try await ask(seat: kind == "appears" ? 0 : 1)
                }
                stage.putAllow(under: pointer)
                let second = try await click(from: released.index + 1, isDown: true, timeout: 1.5)
                var pair = [first.fact, released.fact]
                if let second {
                    pair.append(second.fact)
                    if let up = try await click(from: second.index + 1, isDown: false) { pair.append(up.fact) }
                }
                await OverlayStage.delivered()
                let isOpen = stage.promptPanel != nil
                if let question { _ = await stage.withdraw(question) }
                clicks += pair
                if !isOpen { result = .fail }
                if !isOpen || ClickRules.isDouble(pair) { break }
                guide.askAgain(true)
            }
        }
        return Step(result: result, clicks: clicks)
    }

    /// Case 9 only records what happens: the pointer is moved onto Allow just before the owner clicks.
    private func warpedClick() async throws -> Step {
        let question = try await settled()
        guard let allow = stage.promptButtons?.allow, let target = OverlayStage.center(of: allow) else {
            throw Broken(reason: "the prompt has no buttons")
        }
        // After the last step the pointer usually rests in the field already.
        let mark = inbox.mark
        if !isPointerInField { _ = try await next(from: mark) { if case .pointerEnteredField = $0 { true } else { false } } }
        try await pause(0.4)
        CGWarpMouseCursorPosition(target)
        guard let down = try await click(from: mark, isDown: true), let up = try await click(from: down.index + 1, isDown: false) else {
            throw Broken(reason: "no click arrived")
        }
        await OverlayStage.delivered()
        let isOpen = stage.promptPanel != nil
        _ = await stage.withdraw(question)
        return Step(result: .pass, clicks: [down.fact, up.fact], detail: ["recordOnly": true, "answered": !isOpen])
    }

    private var isPointerInField: Bool {
        guard let window = guide.field.window else { return false }
        return guide.field.bounds.contains(guide.field.convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    /// Case 10b, only when posted shortcuts did not arrive in case 10a.
    private func shortcut() async throws {
        guard let index = OverlayCases.shortcut(in: stage.stopTitle) else { throw Broken(reason: "no shortcut is registered") }
        let page = GuidePage.shortcut(GuidePage.shortcutKeys[index])
        try await step("10b", page) {
            var result = Result.pass
            for (number, situation) in ["other app", "prompt", "menu"].enumerated() {
                guide.show(page, count: number + 1)
                while true {
                    await stage.host.resume()
                    if situation == "prompt" { _ = try await ask() }
                    let before = await stage.stopCount()
                    while await !OverlayStage.wait(0.5, until: { await self.stage.stopCount() > before }) {
                        if inbox.isClosed { throw Closed() }
                    }
                    let wasOpen = stage.menuIsOpen
                    let promptGone = await OverlayStage.wait(1) { self.stage.promptPanel == nil }
                    // Time to see the icon.
                    try await pause(2)
                    if await !stage.host.snapshot().isStopped || !promptGone { result = .fail }
                    if situation != "menu" || wasOpen { break }
                    guide.askAgain(true)
                }
            }
            await stage.host.resume()
            return Step(result: result)
        }
    }

    /// Case 15.
    private func unplug() async throws -> Step {
        func isPresent(_ id: CGDirectDisplayID) -> Bool { NSScreen.screens.contains { Self.displayID($0) == id } }
        guard let external = NSScreen.screens.first(where: { Self.displayID($0).map { CGDisplayIsBuiltin($0) == 0 } == true }),
              let id = Self.displayID(external), NSScreen.screens.count > 1
        else {
            _ = try await next(from: inbox.mark) { if case .button(.skip) = $0 { true } else { false } }
            return Step(result: .skipped, detail: ["displays": NSScreen.screens.count])
        }
        let area = external.visibleFrame
        let corner = OverlayPoster.flip(CGPoint(x: area.minX, y: area.maxY))
        stage.directory.frames[stage.windows[0]] = CGRect(origin: corner, size: area.size)
        await stage.moveCursor(0, to: WindowPoint(x: area.width / 3, y: area.height / 2))
        let question = try await ask(seat: 1)
        if let panel = stage.promptPanel {
            panel.setFrameOrigin(CGPoint(x: area.maxX - panel.frame.width - 40, y: area.maxY - panel.frame.height - 40))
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
                    return Step(result: .skipped)
                }
            }
            // macOS moves windows by itself for a moment after a change.
            try await pause(1.5)
            isComplete = isComplete && everythingIsOnADisplay && stage.overlay.activity.displayLinks == 0
        }
        _ = await stage.withdraw(question)
        let rests = await OverlayStage.wait(2) { self.stage.isAtRest }
        return Step(result: isComplete && rests ? .pass : .fail, detail: ["complete": isComplete, "atRest": rests])
    }

    private static func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private var everythingIsOnADisplay: Bool {
        guard let prompt = stage.promptPanel, let cursor = stage.cursorPanels.first else { return false }
        return [prompt, cursor].allSatisfy { panel in NSScreen.screens.contains { $0.frame.contains(panel.frame) } }
    }

    /// Case 20: with less motion the cursor jumps without a display link, and afterwards it glides again.
    private func reduceMotion() async throws -> Step {
        let corner = OverlayPoster.flip(CGPoint(x: guide.frame.maxX + 40, y: guide.frame.maxY))
        stage.directory.frames[stage.windows[0]] = CGRect(origin: corner, size: CGSize(width: 500, height: 300))
        await stage.moveCursor(0, to: WindowPoint(x: 20, y: 20))
        var links: [Bool] = []
        for isReduced in [true, false] {
            while true {
                _ = try await next(from: inbox.mark) { if case .button(.goOn) = $0 { true } else { false } }
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion == isReduced { break }
                guide.askAgain(true)
            }
            guide.askAgain(false)
            _ = await OverlayStage.wait(2) { self.stage.isAtRest }
            var ran = false
            for x in [420.0, 20.0] {
                let move = Task { await stage.moveCursor(0, to: WindowPoint(x: x, y: 200)) }
                ran = await OverlayStage.wait(0.8) { self.stage.overlay.activity.displayLinks == 1 } || ran
                await move.value
                _ = await OverlayStage.wait(2) { self.stage.isAtRest }
            }
            links.append(ran)
        }
        return Step(result: links == [false, true] ? .pass : .fail, detail: ["linkWithLessMotion": links[0], "linkAfterwards": links[1]])
    }

    /// Case 17. What the owner hears decides; whether the focus of ProbeTarget moved is recorded beside it.
    private func voiceOver(_ session: TargetSession) async throws -> Step {
        let question = try await ask()
        let mark = session.mark
        let answer = try await next(from: inbox.mark) {
            switch $0 {
            case .button(.heard), .button(.notHeard): true
            default: false
            }
        }
        let moved = session.events(since: mark).contains { $0.kind == "firstResponder" || $0.kind == "key" }
        _ = await stage.withdraw(question)
        guard let answer, case .button(let kind) = inbox.items[answer] else { throw Closed() }
        return Step(result: kind == .heard ? .pass : .fail, detail: ["focusOfTargetMoved": moved])
    }
}

/// When clicks prove what a step asks for.
enum ClickRules {
    /// Real press, posted release, posted press, real release, all on Allow and held for a second.
    static func isHeld(_ clicks: [ClickFact]) -> Bool {
        clicks.map(\.isDown) == [true, false, true, false] && clicks.allSatisfy { $0.place == .allow }
            && clicks[3].arrivedAt - clicks[0].arrivedAt >= 1
    }

    /// The prompt ended after a posted half, before the owner could have let go.
    static func isPosted(_ clicks: [ClickFact]) -> Bool {
        clicks.count > 1 && !clicks[1].isDown && clicks[1].arrivedAt - clicks[0].arrivedAt < 1
    }

    /// The second click hit Allow within half a second of the first one in the field.
    static func isDouble(_ clicks: [ClickFact]) -> Bool {
        clicks.count >= 3 && clicks[0].place == .field && clicks[2].isDown && clicks[2].place == .allow
            && clicks[2].timestamp - clicks[0].timestamp <= 0.5
    }
}
