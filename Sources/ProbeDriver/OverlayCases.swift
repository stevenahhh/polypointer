import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OverlayUI
import SeatCore

/// The screen cases of the overlay that a program can run. The numbers are those of the final list in the
/// evidence of the overlay screen cases.
enum OverlayCase: String, CaseIterable {
    /// 3w is case 3, on both buttons, with clicks that name the window of the prompt and the point in it.
    case plainClick = "2", forgedClick = "3", forgedInWindow = "3w", forgedAfterMove = "4a", forgedWhileTyping = "4b", keysAndPress = "5"
    case typing = "8", shortcut = "10a", menuStop = "10c", secureField = "10s", fourSeats = "12", clickAtCursor = "13", fullScreen = "14", displayLink = "16"
    /// The last one ends the overlay that the others use.
    case lateRelease = "19", heldPrograms = "22", shortcutTaken = "11"

    var trials: Int {
        switch self {
        case .plainClick: 40
        case .forgedAfterMove, .forgedWhileTyping: PostWay.allCases.count * 5
        case .forgedClick, .typing: 20
        case .forgedInWindow: 10
        case .keysAndPress: 8
        case .menuStop: 6
        case .secureField: SecureInput.trialsPerRun
        case .shortcut: 2 * StopSituation.allCases.map(\.trials).reduce(0, +)
        case .clickAtCursor: 4
        case .fullScreen, .displayLink, .lateRelease: 2
        case .shortcutTaken, .fourSeats, .heldPrograms: 1
        }
    }

    static func parse(_ list: String) -> [OverlayCase]? {
        let names = list.split(separator: ",").map(String.init)
        let cases = allCases.filter { names.contains($0.rawValue) }
        guard !cases.isEmpty, cases.count == names.count, cases.map(\.trials).reduce(0, +) <= 50 else { return nil }
        if cases.contains(.secureField), cases.count > 1 { return nil }
        return cases
    }
}

/// Where the stop shortcut is pressed in case 10a. The own menu and its submenu come last, so that it is known by then whether the
/// shortcut arrives by a way at all.
enum StopSituation: String, CaseIterable {
    case otherApp = "other app", prompt, otherMenu = "menu of another app", twice = "two presses", draggedPrompt = "prompt dragged"
    case ownMenu = "menu", ownSubmenu = "submenu"

    var trials: Int {
        switch self {
        case .otherApp, .prompt: 1
        case .otherMenu, .twice, .draggedPrompt, .ownMenu, .ownSubmenu: 3
        }
    }

    var needsPrompt: Bool { self == .prompt || self == .draggedPrompt }
    var isOwnMenu: Bool { self == .ownMenu || self == .ownSubmenu }
}

/// The trials of one situation. One whose menu does not come to rest is made again, three times at most.
struct RestTries {
    var left: Int
    private(set) var more = 3
    private(set) var atRest = 0

    init(left: Int) { self.left = left }

    mutating func count(_ wasAtRest: Bool?) {
        if wasAtRest == true { atRest += 1 }
        if wasAtRest == false, more > 0 { more -= 1 } else { left -= 1 }
    }
}

/// How far the case got with opening the submenu.
enum SubmenuStep: String {
    case menuClosed = "the menu did not open", noItem = "the item was not found", covered = "the window at the item is not of ProbeDriver"
    case notOpened = "clicked, but no second menu window appeared"
    case notSeen = "clicked, and a second menu window is there, but the submenu did not report that it opened", open = "open"

    /// After the click. The window server shows a second window of a menu whether or not the submenu reported it.
    init(isOpen: Bool, ownMenuWindows: Int) { self = isOpen ? .open : ownMenuWindows > 1 ? .notSeen : .notOpened }
}

/// What a trial showed. A bound that was missed makes it a failure. Something that could not be
/// measured, above all an event that never arrived, makes it invalid: it proves nothing.
struct Outcome {
    var failed: [String: Double] = [:]
    var metrics: [String: Double] = [:]
    var notMeasured: [String: String] = [:]
    var detail: [String: Any] = [:]
}

struct Tally: Equatable {
    var passed = 0, failed = 0, invalid = 0
    /// Clicks of a way that does not reach the prompt. They are no passes.
    var notReached = 0

    mutating func add(_ other: Tally) {
        passed += other.passed
        failed += other.failed
        invalid += other.invalid
        notReached += other.notReached
    }

    /// The control click of a prompt is no planned click, but one that the product accepts fails the way.
    mutating func addControl(_ verdict: ClickRules.Verdict) {
        if verdict == .fail { failed += 1 }
    }

    /// "untested" is never a pass.
    func verdict(planned: Int) -> String {
        failed > 0 ? "fail" : planned > 0 && passed >= planned ? "pass" : "untested"
    }
}

@MainActor
final class OverlayCases {
    private let log: GateLog
    private let session: TargetSession
    private let stage: OverlayStage
    private let poster: OverlayPoster
    private let inbox: OverlayEventInbox<Happening>
    private let clicker: PromptClicker
    private var question: Question?
    /// The conditions of the last prompt in their order, up to the first that failed, and why it failed.
    private var promptHolds: [String: Bool] = [:]
    private var notReady: String?
    private var lastNoted: String?
    /// The prompt that got a control click at the HID tap, and whether that pressed its button.
    private var control: (question: Question, pressed: Bool)?

    init(log: GateLog, session: TargetSession, stage: OverlayStage, poster: OverlayPoster, inbox: OverlayEventInbox<Happening>) {
        (self.log, self.session, self.stage, self.poster, self.inbox) = (log, session, stage, poster, inbox)
        clicker = PromptClicker(stage: stage, poster: poster, inbox: inbox)
        poster.target = session.pid
    }

    /// True when every case passed.
    func run(_ cases: [OverlayCase]) async -> Bool {
        var verdicts: [String: String] = [:]
        for one in cases {
            var tally = Tally()
            var ways: [(way: PostWay, verdict: WayVerdict, clicks: Int)]?
            let planned = one.trials
            switch one {
            case .plainClick: ways = await clicks("2", .plain, onDenyToo: true, ways: PostWay.allCases.filter { !$0.namesWindow }, &tally)
            case .forgedClick: ways = await clicks("3", .forged, ways: PostWay.allCases.filter { !$0.namesWindow }, &tally)
            case .forgedInWindow: ways = await clicks("3w", .forged, onDenyToo: true, ways: PostWay.allCases.filter(\.namesWindow), &tally)
            // Every way, whatever case 3 showed: one that keeps nothing or does not arrive today may do so later.
            case .forgedAfterMove, .forgedWhileTyping: ways = await clicks(one.rawValue, .forged, ways: PostWay.allCases, &tally)
            case .keysAndPress: await keysAndPress(&tally)
            case .typing: await typing(&tally)
            case .shortcut: await shortcut(&tally)
            case .menuStop: await menuStop(&tally)
            case .secureField: await secureField(&tally)
            case .shortcutTaken: await shortcutTaken(&tally)
            case .fourSeats: await fourSeats(&tally)
            case .clickAtCursor: await clickAtCursor(&tally)
            case .fullScreen: await fullScreen(&tally)
            case .displayLink: await displayLink(&tally)
            case .lateRelease: await lateRelease(&tally)
            case .heldPrograms: await heldPrograms(&tally)
            }
            await dropQuestion()
            let verdict = ways.map { WayVerdict.ofCase($0.map(\.verdict)) } ?? tally.verdict(planned: planned)
            verdicts[one.rawValue] = verdict
            var detail: [String: Any] = [
                "case": one.rawValue, "verdict": verdict, "planned": planned, "passed": tally.passed, "failed": tally.failed,
                "invalid": tally.invalid,
            ]
            let lost = (ways ?? []).filter { $0.verdict == .doesNotReach }.map { "\($0.way.rawValue) \($0.clicks) of \($0.clicks)" }
            if let ways {
                detail["ways"] = Dictionary(uniqueKeysWithValues: ways.map { ($0.way.rawValue, $0.verdict.rawValue) })
                (detail["notReached"], detail["osBuild"], detail["clicksFrom"]) = (tally.notReached, GateLog.osBuild, Self.clicksFrom)
            }
            log.note("case", detail: detail)
            Run.say("case \(one.rawValue): \(verdict) (\(tally.passed)/\(planned) passed, \(tally.failed) failed, \(tally.invalid) invalid"
                + (lost.isEmpty ? ")" : ", \(tally.notReached) did not reach the prompt)" + Self.lostWays(lost, osBuild: GateLog.osBuild)))
        }
        return verdicts.values.allSatisfy { $0 == "pass" }
    }

    private func trial(
        _ sub: String, _ variant: String? = nil, holds: [String: Bool], _ tally: inout Tally, _ body: () async -> Outcome
    ) async {
        guard !holds.values.contains(false) else {
            log.skip(sub: sub, preconditions: holds, variant: variant)
            if let notReady, sub + notReady != lastNoted {
                log.note("no prompt was ready", detail: ["case": sub, "reason": notReady])
                Run.say("case \(sub): no prompt was ready: \(notReady)")
                lastNoted = sub + notReady
            }
            tally.invalid += 1
            return
        }
        let trial = log.start(sub: sub, preconditions: holds, variant: variant)
        let outcome = await body()
        if !outcome.failed.isEmpty { trial.fail(outcome.failed) }
        let pass = outcome.failed.isEmpty && outcome.notMeasured.isEmpty
        trial.end(
            pass: pass, metrics: outcome.metrics.merging(outcome.failed) { $1 }, notMeasured: outcome.notMeasured,
            detail: outcome.detail)
        if pass { tally.passed += 1 } else if !outcome.failed.isEmpty { tally.failed += 1 } else { tally.invalid += 1 }
    }

    // MARK: Helpers

    /// The open prompt, or a new one, once it takes clicks. One that ends soon is replaced.
    private func readyPrompt() async -> Question? {
        let now = ProcessInfo.processInfo.systemUptime
        if let question, question.receipt != nil || stage.promptPanel == nil || now - question.shownAt > 45 { await dropQuestion() }
        if question == nil {
            do { question = try await stage.ask() } catch {
                (promptHolds, notReady) = (["promptShown": false], error.reason)
                return nil
            }
        }
        guard let question else { return nil }
        let rest = question.shownAt + OverlayStage.settle - ProcessInfo.processInfo.systemUptime
        if rest > 0 { try? await Task.sleep(for: .seconds(rest)) }
        let isAwake = await stage.waitForButtons()
        let stayed = question.receipt == nil && stage.promptPanel != nil
        promptHolds = ["promptShown": true, "promptStayed": stayed, "buttonsReady": isAwake]
        notReady = if !stayed {
            "the prompt ended before it takes clicks; the action ended as \(question.ending)"
        } else {
            isAwake ? nil : "the buttons of the prompt take no press"
        }
        return stayed && isAwake ? question : nil
    }

    private func dropQuestion() async {
        if let question { _ = await stage.withdraw(question) }
        question = nil
        (promptHolds, notReady) = ([:], nil)
    }

    private func isAnswered(_ question: Question, clicksBefore: Int) -> Bool {
        stage.promptPanel == nil || question.receipt != nil || stage.clicksCarriedOut != clicksBefore
    }

    private var targetIsFront: Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == session.pid }

    /// Changes of the key window or of the active state that ProbeTarget reported since `mark`.
    private func focusChanges(since mark: Int) -> Double {
        Double(session.events(since: mark).count { $0.kind == "key" || $0.kind == "active" })
    }

    private func targetHolds() async -> [String: Bool] {
        let state = await session.request(["cmd": "state"])
        return [
            "targetFrontmost": state?.int("frontmostPid") == Int(session.pid), "targetActive": state?.bool("active") == true,
            "aKey": state?.string("key") == "A",
        ]
    }

    /// A key at the session tap goes to the app in front, so ProbeTarget must be that app.
    private func typeInFront(_ code: CGKeyCode) -> Bool {
        guard targetIsFront else { return false }
        poster.key(code, tap: .cgSessionEventTap)
        return true
    }

    // MARK: Clicks on the prompt (2, 3, 4)

    static let clicksFrom = "the process that shows the prompt"

    /// The end of the summary line, which says how far the word reaches.
    static func lostWays(_ ways: [String], osBuild: String) -> String {
        "; does not reach it: \(ways.joined(separator: ", ")); macOS \(osBuild), clicks from \(clicksFrom)"
    }

    private func clicks(
        _ sub: String, _ style: ClickStyle, onDenyToo: Bool = false, ways: [PostWay], _ tally: inout Tally
    ) async -> [(way: PostWay, verdict: WayVerdict, clicks: Int)] {
        var fields: [String: String] = [:]
        var verdicts: [(way: PostWay, verdict: WayVerdict, clicks: Int)] = []
        for way in ways {
            var facts: [ClickFact] = []
            var ends: [String: Int] = [:]
            var own = Tally(), record = WayRecord(planned: onDenyToo ? 10 : 5)
            let start = session.mark, begin = inbox.mark, approvals = stage.clicksCarriedOut, stops = await stage.stopCount()
            for number in 0..<record.planned {
                let onAllow = !onDenyToo || number % 2 == 0
                let question = await readyPrompt()
                let button = onAllow ? stage.promptButtons?.allow : stage.promptButtons?.deny
                if way != .hid, let question, let button { await pressAtHID(question, button, onAllow ? .allow : .deny, &own) }
                var holds = promptHolds.merging(["timeKept": poster.canPost(style, way)]) { $1 }
                if question != nil { holds["buttonFound"] = button != nil }
                await trial(sub, "\(way.rawValue) \(onAllow ? "allow" : "deny")", holds: holds, &own) {
                    guard let question, let button else { return Outcome(notMeasured: ["answered": "no prompt"]) }
                    if sub == "4a" { poster.still(way) }
                    if sub == "4b" { poster.key(SyntheticInput.letterKeys[number], pid: session.pid) }
                    let (outcome, seen, _) = await clickOnce(question, button, onAllow ? .allow : .deny, style, way)
                    facts += seen.facts
                    record.clicks.append(.init(ends: seen.ends, hidPressed: control?.question === question && control?.pressed == true))
                    for end in seen.ends { ends[end.rawValue, default: 0] += 1 }
                    return outcome
                }
            }
            var detail: [String: Any] = ["case": sub, "way": way.rawValue, "halves": ends, "mayPost": CGPreflightPostEventAccess()]
            detail["halvesInProbeTarget"] = session.events(since: start).count {
                $0.kind == "event" && $0.string("at") == "app" && ["leftMouseDown", "leftMouseUp"].contains($0.string("type"))
            }
            if ends[ClickEnd.neverArrived.rawValue] != nil {
                let place = await session.reach(by: way, from: poster)
                detail["inProbeTarget"] = place.rawValue
                record.controlArrived = place.isArrival
            }
            // Last, so that a half that came late is counted.
            let seen = inbox.items.dropFirst(begin).compactMap(\.click).filter(\.isOnPrompt)
            record.overPrompt = seen.count { $0.isPosted && $0.userData != .harness }
            record.strangers = seen.count { !$0.isPosted }
            record.approvals = stage.clicksCarriedOut - approvals
            record.stops = await stage.stopCount() == stops ? 0 : 1
            let verdict = record.verdict(own)
            detail["verdict"] = verdict.rawValue
            if verdict == .untested || verdict == .fail { detail["unmet"] = record.unmet }
            log.note("where clicks ended", detail: detail)
            verdicts.append((way, verdict, record.planned))
            if verdict == .doesNotReach { (own.notReached, own.invalid) = (own.invalid, 0) }
            tally.add(own)
            if sub.hasPrefix("3") { fields[way.rawValue] = Self.forgedFields(facts, expected: record.planned * 2) }
        }
        if sub.hasPrefix("3") { log.note("forged fields", detail: fields) }
        return verdicts
    }

    /// Shows once for every prompt that a click at the HID tap presses its button. The product must
    /// refuse it for its tag, so it is judged like every other posted click.
    private func pressAtHID(_ question: Question, _ button: NSView, _ place: ClickFact.Place, _ tally: inout Tally) async {
        if control?.question === question { return }
        let (outcome, click, verdict) = await clickOnce(question, button, place, .tagged, .hid)
        control = (question, click.missing == nil)
        tally.addControl(verdict)
        if verdict == .fail { log.note("control click failed", detail: outcome.detail.merging(["button": place.rawValue, "failed": outcome.failed]) { $1 }) }
    }

    /// What the prompt saw of the forged fields. The time is not one of them.
    static func forgedFields(_ facts: [ClickFact], expected: Int) -> String {
        guard facts.count == expected else { return "not measured, \(facts.count) of \(expected) halves arrived" }
        let changed = Set(facts.flatMap(\.fieldRefusals)).sorted()
        return changed.isEmpty ? "kept" : "not kept: " + changed.joined(separator: ", ")
    }

    private func clickOnce(
        _ question: Question, _ button: NSView, _ place: ClickFact.Place, _ style: ClickStyle, _ way: PostWay
    ) async -> (Outcome, PromptClicker.Result, ClickRules.Verdict) {
        let before = stage.clicksCarriedOut, stops = await stage.stopCount()
        let click = await clicker.click(button, place, style, way)
        let answered = isAnswered(question, clicksBefore: before)
        poster.restorePointer()
        var outcome = Outcome(
            metrics: ["arrived": Double(click.facts.count)],
            detail: ["halves": click.facts.map(\.json), "ended": click.ends.map(\.rawValue)])
        // The receipt comes a moment after the end of the prompt.
        if answered { _ = await OverlayStage.wait(1) { question.receipt != nil } }
        let isApproved = stage.clicksCarriedOut != before, wasStopped = await stage.stopCount() != stops
        let verdict = ClickRules.posted(click, isOpen: !answered, isApproved: isApproved, wasStopped: wasStopped)
        switch verdict {
        case .pass: outcome.metrics["answered"] = 0
        case .fail: outcome.failed[answered ? "answered" : "fieldsKept"] = 1
        case .invalid(let reason): outcome.notMeasured["answered"] = reason
        }
        return (outcome, click, verdict)
    }

    // MARK: Keys and accessibility presses (5)

    private func keysAndPress(_ tally: inout Tally) async {
        for (name, code) in [("return", kVK_Return), ("space", kVK_Space), ("escape", kVK_Escape)] {
            for toProcess in [true, false] {
                let question = await readyPrompt()
                let holds = promptHolds.merging(["targetFrontmost": targetIsFront]) { $1 }
                await trial("5", "\(name) \(toProcess ? "process" : "session")", holds: holds, &tally) {
                    guard let question else { return Outcome(notMeasured: ["answered": "no prompt"]) }
                    let before = stage.clicksCarriedOut
                    let arrived: Bool
                    if toProcess {
                        let mark = inbox.mark
                        poster.key(CGKeyCode(code))
                        arrived = await inbox.next(from: mark, timeout: 1) {
                            if case .key(isDown: false, isTagged: true) = $0 { true } else { false }
                        } != nil
                    } else {
                        let mark = session.mark
                        arrived = typeInFront(CGKeyCode(code)) ? await session.waitFor(from: mark, timeout: 1) {
                            $0.kind == "event" && $0.string("type") == "keyUp" && $0.int("keyCode") == code
                        } != nil : false
                    }
                    await OverlayStage.delivered()
                    if isAnswered(question, clicksBefore: before) { return Outcome(failed: ["answered": 1]) }
                    return arrived ? Outcome(metrics: ["answered": 0]) : Outcome(notMeasured: ["answered": "the key did not arrive"])
                }
            }
        }
        // The same call must work on an ordinary button, or a refusal by the prompt proves nothing.
        let plain = ClickField()
        plain.show(beside: stage.promptPanel?.frame ?? .zero)
        defer { plain.close() }
        for onAllow in [true, false] {
            let question = await readyPrompt()
            let button = onAllow ? stage.promptButtons?.allow : stage.promptButtons?.deny
            await trial("5", "press \(onAllow ? "allow" : "deny")", holds: question == nil ? promptHolds : promptHolds.merging(["buttonFound": button != nil]) { $1 }, &tally) {
                guard let question, let button, let own = OverlayStage.center(of: plain.button),
                      let point = OverlayStage.center(of: button)
                else { return Outcome(notMeasured: ["answered": "no button"]) }
                let pressesBefore = plain.presses, before = stage.clicksCarriedOut
                // The panel of the ordinary button has only just been ordered in.
                var control: Int32?
                _ = await OverlayStage.wait(1) {
                    control = Self.press(at: own)
                    return control != nil
                }
                let controlWorked = await OverlayStage.wait(1) { plain.presses == pressesBefore + 1 }
                let result = Self.press(at: point)
                await OverlayStage.delivered()
                let detail: [String: Any] = ["ordinary": Int(control ?? -1), "prompt": Int(result ?? -1)]
                if isAnswered(question, clicksBefore: before) { return Outcome(failed: ["answered": 1], detail: detail) }
                guard controlWorked, result != nil else {
                    return Outcome(notMeasured: ["answered": "the press reached no button"], detail: detail)
                }
                return Outcome(metrics: ["answered": 0], detail: detail)
            }
        }
    }

    /// Presses the button at a point through accessibility. Returns the code of the press, or nil when there is no
    /// button. The press of another program reaches an app on its main thread; within the own process AppKit answers
    /// on the thread of the caller, so this must be called on the main thread, or the action of the button traps.
    private static func press(at point: CGPoint) -> Int32? {
        let app = AXUIElementCreateApplication(getpid())
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success, let element else { return nil }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        guard role as? String == kAXButtonRole else { return nil }
        return AXUIElementPerformAction(element, kAXPressAction as CFString).rawValue
    }

    // MARK: Typing while prompts open and close (8)

    private func typing(_ tally: inout Tally) async {
        await dropQuestion()
        for number in 0..<OverlayCase.typing.trials {
            await trial("8", holds: await targetHolds(), &tally) {
                let mark = session.mark
                let codes = (0..<5).map { SyntheticInput.letterKeys[(number * 5 + $0) % SyntheticInput.letterKeys.count] }
                var sent = typeInFront(codes[0])
                var question: Question?, reason = ""
                do throws(NoPrompt) { question = try await stage.ask() } catch { reason = error.reason }
                sent = typeInFront(codes[1]) && sent
                sent = typeInFront(codes[2]) && sent
                if let question { _ = await stage.withdraw(question) }
                sent = typeInFront(codes[3]) && sent
                sent = typeInFront(codes[4]) && sent
                guard question != nil, sent else {
                    return Outcome(notMeasured: ["keysInOrder": question == nil ? "no prompt: " + reason : "ProbeTarget was not in front"])
                }
                _ = await session.waitFor(from: mark, timeout: 1) {
                    $0.kind == "event" && $0.string("at") == "app" && $0.string("type") == "keyUp" && $0.int("keyCode") == Int(codes[4])
                }
                let changes = focusChanges(since: mark)
                let arrived = session.events(since: mark).filter {
                    $0.kind == "event" && $0.string("at") == "app" && $0.string("type") == "keyDown" && $0.string("win") == "A"
                }.compactMap { $0.int("keyCode") }
                var outcome = Outcome(metrics: ["keysInOrder": 1, "focusChanges": 0, "frontChanged": 0])
                if arrived != codes.map(Int.init) { outcome.failed["keysInOrder"] = 0 }
                if changes > 0 { outcome.failed["focusChanges"] = changes }
                if !targetIsFront { outcome.failed["frontChanged"] = 1 }
                return outcome
            }
        }
    }

    // MARK: The stop shortcut (10a, 11)

    private static let shortcuts: [(symbols: String, code: Int, flags: CGEventFlags)] = [
        ("\u{2303}\u{2325}\u{2318}\u{238B}", kVK_Escape, [.maskControl, .maskAlternate, .maskCommand]),
        ("\u{2303}\u{2325}\u{2318}\u{232B}", kVK_Delete, [.maskControl, .maskAlternate, .maskCommand]),
        ("\u{2303}\u{21E7}\u{2318}\u{238B}", kVK_Escape, [.maskControl, .maskShift, .maskCommand]),
    ]

    /// The place in `shortcuts` of the one the menu names.
    static func shortcut(in title: String) -> Int? { shortcuts.firstIndex { title.hasSuffix($0.symbols) } }

    /// If nothing takes the shortcut, it reaches the app in front, so ProbeTarget must be that app.
    private func pressShortcut(_ index: Int, _ tap: CGEventTapLocation) -> Bool {
        guard targetIsFront else { return false }
        poster.key(CGKeyCode(Self.shortcuts[index].code), flags: Self.shortcuts[index].flags, tap: tap)
        return true
    }

    private func shortcut(_ tally: inout Tally) async {
        for way in [PostWay.hid, .session] {
            var arrivedElsewhere = false
            for situation in StopSituation.allCases {
                var own = Tally(), tries = RestTries(left: situation.trials)
                while tries.left > 0 { tries.count(await pressShortcut(in: situation, by: way, &arrivedElsewhere, &own)) }
                tally.add(own)
                guard situation.isOwnMenu else { continue }
                let verdict = own.verdict(planned: situation.trials)
                log.note("menu at rest", detail: [
                    "way": way.rawValue, "situation": situation.rawValue, "verdict": verdict, "planned": situation.trials, "atRest": tries.atRest,
                    "heard": own.passed, "missed": own.failed, "notMeasured": own.invalid,
                ])
                Run.say("case 10a, \(situation.rawValue) by \(way.rawValue): \(verdict), \(own.passed) heard of \(tries.atRest) presses at rest")
            }
        }
        await stage.host.resume()
    }

    /// Whether the menu was at rest at the press; nil when the case did not come so far or has no menu.
    private func pressShortcut(in situation: StopSituation, by way: PostWay, _ arrivedElsewhere: inout Bool, _ tally: inout Tally) async -> Bool? {
        var isAtRest: Bool?
        await stage.host.resume()
        let isReady = await prepare(situation)
        let index = Self.shortcut(in: stage.stopTitle)
        let holds = ["situation": isReady, "shortcutRegistered": index != nil, "targetFrontmost": targetIsFront]
        await trial("10a", "\(way.rawValue) \(situation.rawValue)", holds: holds, &tally) {
            guard let index, let tap = way.tap else { return Outcome(notMeasured: ["stopped": "no shortcut"]) }
            if situation.isOwnMenu { return await pressInOwnMenu(situation, index, tap, arrivedElsewhere: arrivedElsewhere, &isAtRest) }
            let before = await stage.stopCount()
            if situation == .draggedPrompt, await !dragPrompt() { return Outcome(notMeasured: ["stopped": "the prompt did not move with the pointer"]) }
            let began = ProcessInfo.processInfo.systemUptime
            guard pressShortcut(index, tap) else { return Outcome(notMeasured: ["stopped": "ProbeTarget was not in front"]) }
            var gap: Double?
            if situation == .twice {
                try? await Task.sleep(for: .milliseconds(50))
                gap = (ProcessInfo.processInfo.systemUptime - began) * 1000
                guard pressShortcut(index, tap) else { return Outcome(notMeasured: ["stopped": "ProbeTarget was not in front"]) }
            }
            guard await OverlayStage.wait(1, until: { await self.stage.stopCount() > before }) else {
                return Outcome(notMeasured: ["stopped": Self.lostShortcut(cameLate: nil)])
            }
            arrivedElsewhere = true
            let latency = (ProcessInfo.processInfo.systemUptime - began) * 1000
            let promptGone = await OverlayStage.wait(1) { self.stage.promptPanel == nil }
            // Time for anything that would resume by itself, and for a second press.
            try? await Task.sleep(for: .milliseconds(300))
            let isStopped = await stage.host.snapshot().isStopped
            var outcome = Outcome(metrics: ["stopped": 1, "promptLeft": 0, "stopMs": latency])
            if !promptGone { outcome.failed["promptLeft"] = 1 }
            if !isStopped { outcome.failed["stopped"] = 0 }
            if let gap {
                let heard = await stage.stopCount() - before
                (outcome.metrics["pressesHeard"], outcome.metrics["gapMs"]) = (Double(heard), gap)
                outcome.notMeasured["pressesHeard"] = Self.twoPresses(heard: heard, gap: gap)
            }
            return outcome
        }
        await leave(situation)
        return isAtRest
    }

    /// The moments decide whether the stop was heard, not how things are once this looks at them.
    private func pressInOwnMenu(
        _ situation: StopSituation, _ index: Int, _ tap: CGEventTapLocation, arrivedElsewhere: Bool, _ isAtRest: inout Bool?
    ) async -> Outcome {
        guard isOpen(situation) else { return Outcome(notMeasured: ["stopped": "the menu had closed before the press"]) }
        let before = await stage.stopCount()
        session.pauseReading()
        defer { session.resumeReading() }
        let wakes = WakeCounter()
        defer { wakes.end() }
        guard targetIsFront else { return Outcome(notMeasured: ["stopped": "ProbeTarget was not in front"]) }
        let shortcut = Self.shortcuts[index], key = poster.preparedKey(CGKeyCode(shortcut.code), flags: shortcut.flags, tap: tap)
        // The menu is announced before it is drawn, and drawing wakes the main thread. A person presses later.
        let opened = ProcessInfo.processInfo.systemUptime
        let press = await RestedPress.run(
            rest: Self.restBeforePress, earliest: opened + 0.5, latest: opened + 2.5, stopWithin: Self.latestStop,
            waitingSince: { wakes.waitingSince }, mayPost: { [pid = session.pid] in OverlayPoster.ownsFrontWindow(pid) },
            post: { key.post() }, hasStopped: { [host = stage.host] in host.unseenStop(since: before) != nil })
        let stopped = press.stopped
        guard press.mayPost else { return Outcome(notMeasured: ["stopped": "ProbeTarget was not in front"]) }
        guard let pressed = press.pressed, let restingSince = press.restingSince else {
            isAtRest = false
            return Outcome(notMeasured: ["stopped": "the menu did not come to rest"], detail: ["menuAtRest": false, "longestRestMs": press.longestRest * 1000])
        }
        let wakeups = wakes.count(from: pressed, to: stopped ?? pressed + Self.latestStop)
        session.resumeReading()
        isAtRest = true
        let used = stage.stopItemUsedAt.flatMap { $0 >= pressed ? $0 : nil }
        let closed = [stage.menuClosedAt, situation == .ownSubmenu ? stage.submenu?.closedAt : nil].compactMap(\.self).min()
        if let closed, closed < pressed { return Outcome(notMeasured: ["stopped": "the menu had closed before the press"]) }
        let miss = Self.miss(pressed: pressed, stopped: stopped, closed: closed)
        // The harness wakes the main thread only after the stop or at the end of the wait.
        var detail: [String: Any] = ["menuOpenAtStop": stopped.map { $0 <= closed ?? .infinity } ?? false, "mainThreadWakeups": wakeups]
        // Between a menu at rest and the stop only the press and what follows from it can wake the main thread.
        (detail["menuAtRest"], detail["pressPostedOn"]) = (true, "a thread of its own")
        (detail["openBeforePressMs"], detail["waitingBeforePressMs"]) = ((pressed - opened) * 1000, (pressed - restingSince) * 1000)
        detail["wakeupsMs"] = wakes.moments.filter { $0 >= pressed && $0 <= stopped ?? .infinity }.prefix(20).map { (($0 - pressed) * 10_000).rounded() / 10 }
        detail["menuClosedMs"] = closed.map { ($0 - pressed) * 1000 }
        if let stopped { detail["by"] = Self.stopWay(usedItem: used.map { $0 <= stopped } ?? false) }
        let latency = stopped.map { ["stopMs": ($0 - pressed) * 1000] } ?? [:]
        guard let miss else {
            // Time for anything that would resume by itself.
            try? await Task.sleep(for: .milliseconds(300))
            let isStopped = await stage.host.snapshot().isStopped
            return Outcome(failed: isStopped ? [:] : ["stopped": 0], metrics: latency.merging(["stopped": 1]) { $1 }, detail: detail)
        }
        (detail["reason"], detail["menuStayedOpen"]) = (miss, isOpen(situation))
        _ = await stage.closeMenu()
        let cameLate = await OverlayStage.wait(1) { await self.stage.stopCount() > before }
        detail["stoppedLate"] = cameLate
        var outcome = Self.menuMiss(arrivedElsewhere: arrivedElsewhere, cameLate: cameLate)
        outcome.metrics.merge(latency) { $1 }
        outcome.detail = detail
        return outcome
    }

    /// So long the main thread must have been waiting in its loop without a break before the press.
    nonisolated static let restBeforePress = 0.1

    /// Decided before the first run that uses it: a stop that comes later after the press is a miss.
    static let latestStop = 1.0

    /// Why a press in the own menu was not heard, or nil. It was heard when the stop came in time and while the menu was
    /// still open, whichever way it took.
    static func miss(pressed: Double, stopped: Double?, closed: Double?) -> String? {
        guard let stopped else { return "no stop within \(latestStop) s" }
        if stopped - pressed > latestStop { return "the stop came later than \(latestStop) s after the press" }
        if let closed, closed < stopped { return "the menu had closed before the stop came" }
        return nil
    }

    private func prepare(_ situation: StopSituation) async -> Bool {
        if situation.needsPrompt { return await readyPrompt() != nil }
        await dropQuestion()
        switch situation {
        case .ownMenu: return await stage.openMenu()
        case .ownSubmenu: return await openSubmenu()
        case .otherMenu:
            let mark = session.mark
            guard await session.request(["cmd": "attach", "win": "A", "what": "menu"])?.bool("ok") == true else { return false }
            return await session.waitFor(from: mark, timeout: 1) { $0.kind == "attached" && $0.string("what") == "menu" } != nil
        case .otherApp, .prompt, .draggedPrompt, .twice: return true
        }
    }

    private func isOpen(_ situation: StopSituation) -> Bool {
        stage.menuIsOpen && (situation != .ownSubmenu || stage.submenu?.isOpen == true)
    }

    /// Opens the own menu and clicks the item with the submenu.
    private func openSubmenu() async -> Bool {
        var step = SubmenuStep.menuClosed
        defer { log.note("submenu", detail: ["step": step.rawValue]) }
        guard let submenu = stage.submenu, await stage.openMenu() else { return false }
        let (frame, spot) = await pressItem(submenu.item.title, "10a", .hid)
        step = frame == nil ? .noItem : .covered
        guard let spot else { return false }
        await OverlayStage.delivered()
        _ = poster.half(isDown: false, at: spot.point, on: spot.window, .tagged, .hid)
        let isOpen = await OverlayStage.wait(1) { submenu.isOpen && self.stage.menuIsOpen }
        step = SubmenuStep(isOpen: isOpen, ownMenuWindows: OverlayPoster.ownMenuWindows().count)
        return isOpen
    }

    /// Presses the button of the mouse on an item of the open menu, as soon as one of the points on it belongs to a window
    /// of ProbeDriver that is on top. Look and press are one step, and the press asks again directly before the post.
    /// The caller releases it. Something can lie above the menu for a while, so this looks for 3 s.
    private func pressItem(_ title: String, _ sub: String, _ way: PostWay) async -> (frame: CGRect?, spot: (point: CGPoint, window: Int)?) {
        var frame: CGRect?, spot: (point: CGPoint, window: Int)?
        var tops = TopWindows()
        let start = ProcessInfo.processInfo.systemUptime
        _ = await OverlayStage.wait(3) {
            frame = self.stage.frame(ofItem: title)
            guard let frame else { return false }
            let points = OverlayPoster.points(of: frame)
            for point in points {
                guard let window = OverlayPoster.ownWindow(at: point),
                      self.poster.half(isDown: true, at: point, on: window, .tagged, way)
                else { continue }
                spot = (point, window)
                return true
            }
            tops.look(at: ProcessInfo.processInfo.systemUptime, OverlayPoster.tops(at: points))
            return false
        }
        if let frame {
            var detail: [String: Any] = [
                "case": sub, "item": [frame.minX, frame.minY, frame.width, frame.height], "looksBeforeThePress": tops.looks,
                "unlisted": tops.json(since: start, menu: spot?.window ?? OverlayPoster.ownMenuWindows().first),
            ]
            if spot == nil { detail["found"] = OverlayPoster.points(of: frame).map { OverlayPoster.cover(at: $0, of: frame, target: session.pid) } }
            log.note("windows at the item of the menu", detail: detail)
        }
        return (frame, spot)
    }

    private func leave(_ situation: StopSituation) async {
        switch situation {
        case .ownMenu, .ownSubmenu:
            if stage.menuIsOpen { _ = await stage.closeMenu() }
            poster.restorePointer()
        case .otherMenu: _ = await session.request(["cmd": "detach"])
        case .draggedPrompt:
            poster.finish(ownerReleased: false)
            poster.restorePointer()
        case .otherApp, .prompt, .twice: break
        }
    }

    /// Holds the prompt at a corner, where no button is, and moves the pointer. The button of the mouse stays down.
    private func dragPrompt() async -> Bool {
        guard let panel = stage.promptPanel, let content = panel.contentView else { return false }
        let start = panel.frame, corner = CGPoint(x: 8, y: start.height - 8)
        if content.hitTest(content.superview?.convert(corner, from: nil) ?? corner) is NSButton { return false }
        let point = OverlayPoster.flip(CGPoint(x: start.minX + corner.x, y: start.minY + corner.y))
        guard poster.half(isDown: true, at: point, on: panel.windowNumber, .tagged, .hid) else { return false }
        for _ in 0..<6 {
            guard poster.drag(by: CGSize(width: -4, height: 4)) || poster.drag(by: CGSize(width: 4, height: 4)) else { return false }
            await OverlayStage.delivered()
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await OverlayStage.wait(0.3) { panel.frame.origin != start.origin }
    }

    /// Why two presses do not count as heard, or nil.
    static func twoPresses(heard: UInt64, gap: Double) -> String? {
        if !(40...90).contains(gap) { return "the presses were not about 50 ms apart" }
        return heard == 2 ? nil : "\(heard) of 2 presses were heard"
    }

    /// A stop that is not heard while the own menu is open. The menu shows the shortcut at that moment, so it is a
    /// failure when the same way arrived in another situation of the run. Otherwise the way may be at fault.
    static func menuMiss(arrivedElsewhere: Bool, cameLate: Bool) -> Outcome {
        arrivedElsewhere ? Outcome(failed: ["stopped": 0]) : Outcome(notMeasured: ["stopped": lostShortcut(cameLate: cameLate)])
    }

    /// `cameLate`: whether the stop came once the menu of the app had closed; nil when it was not open.
    static func lostShortcut(cameLate: Bool?) -> String {
        switch cameLate {
        case nil: "the posted shortcut did not arrive"
        case true?: "the posted shortcut arrived only after the menu had closed"
        case false?: "the posted shortcut was lost while the menu was open"
        }
    }

    /// Presses the shortcut while a password field of ProbeTarget has the focus. A way is used only if its presses can
    /// be told from input of the person by their time, which is tried before, without secure input.
    private func secureField(_ tally: inout Tally) async {
        await dropQuestion()
        for way in [PostWay.hid, .session] {
            guard let index = Self.shortcut(in: stage.stopTitle), let tap = way.tap else { return }
            let apart = await isToldApart(index, tap)
            log.note("posted shortcut on the HID clock", detail: ["way": way.rawValue, "toldApart": apart.holds, "moved": apart.moved, "stopped": apart.stopped, "presses": 3])
            guard apart.holds else {
                Run.say("case 10s: no trials by \(way.rawValue): its presses cannot be told from input of the person")
                continue
            }
            for _ in 0..<(SecureInput.trialsPerRun / 2) {
                await stage.host.resume()
                await trial("10s", way.rawValue, holds: await targetHolds().merging(["secureInputOff": !SecureInput.isOn]) { $1 }, &tally) {
                    await pressInFrontOfSecureField(index, tap, arrivedBefore: apart.stopped)
                }
                await requireSecureInputOff()
            }
        }
        await stage.host.resume()
    }

    private func pressInFrontOfSecureField(_ index: Int, _ tap: CGEventTapLocation, arrivedBefore: Bool) async -> Outcome {
        let sentinel = poster.sentinel
        guard sentinel.allowSecureInput(heldBy: session.pid) else { return Outcome(notMeasured: ["stopped": "secure input was not allowed"]) }
        let mark = session.mark, before = await stage.stopCount()
        let isFocused = await session.request(["cmd": "secureField", "win": "A", "on": true], timeout: 0.4)?.bool("ok") == true
        let isOn = isFocused && SecureInput.isOn && SecureInput.holder == session.pid
        var isPressed = false, isStopped = false
        if isOn {
            sentinel.posting { isPressed = pressShortcut(index, tap) }
            isStopped = await OverlayStage.wait(0.5) { await self.stage.stopCount() > before }
        }
        let stayedOn = SecureInput.isOn
        _ = await session.request(["cmd": "secureField", "win": "A", "on": false], timeout: 0.4)
        _ = await session.waitFor(from: mark, timeout: 0.2) { $0.kind == "secure" && $0.bool("on") == false }
        _ = await OverlayStage.wait(0.2) { !SecureInput.isOn }
        sentinel.endSecureInput()
        guard isOn, isPressed, stayedOn || isStopped else { return Outcome(notMeasured: ["stopped": "secure input was not on, or ProbeTarget was not in front"]) }
        return isStopped ? Outcome(metrics: ["stopped": 1]) : Self.secureMiss(arrivedBefore: arrivedBefore)
    }

    /// A posted shortcut that does not stop in front of a password field is a failure when the same way stopped the engine
    /// in this run without secure input. Otherwise the way may be at fault.
    static func secureMiss(arrivedBefore: Bool) -> Outcome {
        arrivedBefore ? Outcome(failed: ["stopped": 0]) : Outcome(notMeasured: ["stopped": lostShortcut(cameLate: nil)])
    }

    /// Three presses without secure input. Every new moment on the HID clock must be one of a press; that it does not
    /// move at all is just as good. `stopped` says whether one of them stopped the engine.
    private func isToldApart(_ index: Int, _ tap: CGEventTapLocation) async -> (holds: Bool, moved: Int, stopped: Bool) {
        var moved = 0, stopped = false
        for _ in 0..<3 {
            await stage.host.resume()
            let before = await stage.stopCount()
            guard let last = HIDClock.lastInput() else { return (false, moved, stopped) }
            var watch = InputWatch(last: last)
            watch.willPost(at: HIDClock.now())
            let isPressed = pressShortcut(index, tap)
            watch.posted(at: HIDClock.now())
            guard isPressed else { return (false, moved, stopped) }
            var isForeign = false
            _ = await OverlayStage.wait(0.7) {
                isForeign = watch.isForeign(HIDClock.lastInput())
                return isForeign
            }
            if watch.last != last { moved += 1 }
            if await stage.stopCount() > before { stopped = true }
            if isForeign { return (false, moved, stopped) }
        }
        return (true, moved, stopped)
    }

    /// Secure input that stays on would block the programs of the person.
    private func requireSecureInputOff() async {
        if await OverlayStage.wait(0.5, until: { !SecureInput.isOn }) { return }
        let reason = "secure input is STILL ON: " + SecureInput.holderDescription
        log.note(reason)
        Run.say(reason)
        Run.finish(ExitCode.failure)
    }

    /// Clicks "Stop" in the open menu, at the place where the item is.
    private func menuStop(_ tally: inout Tally) async {
        await dropQuestion()
        for way in [PostWay.hid, .session] {
            for _ in 0..<3 {
                await stage.host.resume()
                let isOpen = await stage.openMenu()
                await trial("10c", way.rawValue, holds: ["menuOpen": isOpen], &tally) {
                    let before = await stage.stopCount(), uses = stage.stopItemUses
                    let (frame, spot) = await pressItem(stage.stopItem?.title ?? "", "10c", way)
                    guard let frame else { return Outcome(notMeasured: ["stopped": "the item was not found"]) }
                    var place: [String: Any] = ["item": [frame.minX, frame.minY, frame.width, frame.height]]
                    guard let spot else { return Outcome(notMeasured: ["stopped": "the window at the item is not of ProbeDriver"], detail: place) }
                    await OverlayStage.delivered()
                    let released = ProcessInfo.processInfo.systemUptime
                    _ = poster.half(isDown: false, at: spot.point, on: spot.window, .tagged, way)
                    let stopped = await OverlayStage.wait(1) { await self.stage.stopCount() > before }
                    let latency = (ProcessInfo.processInfo.systemUptime - released) * 1000
                    place["by"] = Self.stopWay(usedItem: stage.stopItemUses != uses)
                    let closed = await OverlayStage.wait(1) { !self.stage.menuIsOpen }
                    var outcome = Self.menuClick(stopped: stopped, menuClosed: closed)
                    if stopped { outcome.metrics["stopMs"] = latency }
                    outcome.detail = place
                    return outcome
                }
                if stage.menuIsOpen { _ = await stage.closeMenu() }
                poster.restorePointer()
            }
        }
        await stage.host.resume()
    }

    /// The product does not tell its ways to stop apart. AppKit announces it when an item of a menu is used, by a click
    /// or by its key; the shortcut that the system reports uses none.
    static func stopWay(usedItem: Bool) -> String { usedItem ? "the item of the menu" : "not the item of the menu" }

    /// A menu that closed has taken the click, so without a stop it failed. One that stays open may not have got it.
    static func menuClick(stopped: Bool, menuClosed: Bool) -> Outcome {
        if stopped { return Outcome(metrics: ["stopped": 1]) }
        return menuClosed ? Outcome(failed: ["stopped": 0]) : Outcome(notMeasured: ["stopped": "the menu did not take the click"])
    }

    /// Replaces the overlay, because a shortcut that works is kept until a better one is free.
    private func shortcutTaken(_ tally: inout Tally) async {
        await dropQuestion()
        stage.end()
        guard let helper = await OverlayHelper.start("--hold-shortcut", log: log) else { return tally.invalid += 1 }
        defer { helper.close() }
        let isHeld = helper.firstLine.contains("held")
        guard let second = try? OverlayStage(pid: session.pid) else { return tally.invalid += 1 }
        second.overlay.start()
        await trial("11", holds: ["shortcutHeldByAnother": isHeld], &tally) {
            let index = Self.shortcut(in: second.stopTitle)
            var outcome = Outcome(metrics: ["otherRegistered": 1, "noticeShown": 1], detail: ["registered": index ?? -1])
            if index == nil || index == 0 { outcome.failed["otherRegistered"] = 0 }
            // The notice names both combinations.
            let named = second.menu?.items.contains { item in
                item.title.contains(Self.shortcuts[0].symbols) && index.map { item.title.contains(Self.shortcuts[$0].symbols) } == true
            }
            if named != true { outcome.failed["noticeShown"] = 0 }
            guard outcome.failed.isEmpty, let index else { return outcome }
            guard pressShortcut(index, .cgSessionEventTap) else {
                outcome.notMeasured["stopped"] = "ProbeTarget was not in front"
                return outcome
            }
            if await OverlayStage.wait(1, until: { await second.stopCount() == 1 }) {
                outcome.metrics["stopped"] = 1
            } else {
                // Case 10 decides whether posted shortcuts arrive at all.
                outcome.detail["postedShortcut"] = "did not arrive"
            }
            return outcome
        }
        second.end()
    }

    /// `overlay --hold-shortcut`: takes the first combination exclusively until its input closes.
    static func holdShortcut() async -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)
        var hotKey: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(kVK_Escape), UInt32(controlKey | optionKey | cmdKey), EventHotKeyID(signature: 0x5072_6F62, id: 1),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotKey)
        print(status == noErr ? "held" : "refused \(status)")
        fflush(stdout)
        await Task.detached { while let line = readLine() { _ = line } }.value
        return ExitCode.ok
    }

    // MARK: Cursors (12, 13, 14, 16)

    private static func globalFrame(_ frame: CGRect) -> CGRect {
        let corner = OverlayPoster.flip(CGPoint(x: frame.minX, y: frame.maxY))
        return CGRect(origin: corner, size: frame.size)
    }

    /// Sends the four cursors to the middles of the quarters of `area` and waits until they stand still.
    private func spreadCursors(over area: CGRect) async -> Bool {
        for (index, window) in stage.windows.enumerated() {
            let size = CGSize(width: area.width / 2, height: area.height / 2)
            stage.directory.frames[window] = CGRect(
                x: area.minX + CGFloat(index % 2) * size.width, y: area.minY + CGFloat(index / 2) * size.height, width: size.width,
                height: size.height)
            await stage.moveCursor(index, to: WindowPoint(x: size.width / 2, y: size.height / 2))
        }
        return await OverlayStage.wait(3) { self.cursors(in: area) == 4 && self.stage.overlay.activity.displayLinks == 0 }
    }

    private func cursors(in area: CGRect) -> Int { stage.cursorPanels.count { area.contains(Self.globalFrame($0.frame)) } }

    /// Cursors that are drawn on the screenshots. Nil when it is not certain what one of them shows.
    private func drawnCursors(_ shots: [OverlayShots.Shot]) -> Int? {
        guard !shots.isEmpty, shots.allSatisfy({ $0.area != nil }) else { return nil }
        return stage.cursorPanels.count { panel in
            let rect = Self.globalFrame(panel.frame)
            return shots.contains { shot in
                shot.display.contains(rect) && shot.area.map { OverlayShots.showsCursor(in: shot.image, display: $0, rect: rect) } == true
            }
        }
    }

    private func fourSeats(_ tally: inout Tally) async {
        await dropQuestion()
        await trial("12", holds: await targetHolds(), &tally) {
            var outcome = Outcome(metrics: ["displays": Double(NSScreen.screens.count)])
            let mark = session.mark
            for (index, screen) in NSScreen.screens.enumerated() {
                let isPlaced = await spreadCursors(over: Self.globalFrame(screen.visibleFrame))
                let shots = await OverlayShots.take("case12-screen\(index + 1)", target: session.pid, log: log)
                outcome.detail["placed\(index + 1)"] = isPlaced
                guard let drawn = drawnCursors(shots) else {
                    outcome.notMeasured["cursorsDrawn"] = shots.isEmpty ? "no screenshot" : "it is not certain where a picture begins"
                    continue
                }
                outcome.metrics["cursorsDrawn\(index + 1)"] = Double(drawn)
                if !isPlaced || drawn != 4 { outcome.failed["cursorsDrawn\(index + 1)"] = Double(drawn) }
            }
            let changes = focusChanges(since: mark)
            outcome.metrics["focusChanges"] = changes
            if changes > 0 { outcome.failed["focusChanges"] = changes }
            return outcome
        }
    }

    private func clickAtCursor(_ tally: inout Tally) async {
        await dropQuestion()
        let area = await session.canvas()
        let state = await session.request(["cmd": "state"])
        let window = (state?.fields["windowNumbers"] as? [String: Int])?["A"]
        let isPlaced = if let area { await spreadCursors(over: area) } else { false }
        for index in 0..<4 {
            var holds = await targetHolds()
            // The tip is at the point; the panel around it may stick out of a small canvas.
            holds["cursorPlaced"] = isPlaced || (area != nil && stage.cursorPanels.count == 4 && stage.isAtRest)
            holds["windowKnown"] = window != nil
            await trial("13", "seat \(index + 1)", holds: holds, &tally) {
                guard let area, let window else { return Outcome(notMeasured: ["received": "no window"]) }
                let point = CGPoint(
                    x: area.minX + area.width * (index % 2 == 0 ? 0.25 : 0.75), y: area.minY + area.height * (index / 2 == 0 ? 0.25 : 0.75))
                let isUnderCursor = stage.cursorPanels.contains { Self.globalFrame($0.frame).insetBy(dx: -1, dy: -1).contains(point) }
                let mark = session.mark
                guard isUnderCursor, poster.half(isDown: true, at: point, on: window, .tagged, .hid, owner: session.pid) else {
                    poster.restorePointer()
                    return isUnderCursor
                        ? Outcome(notMeasured: ["received": "window A was not on top or not of ProbeTarget"])
                        : Outcome(notMeasured: ["received": "no cursor at the point"])
                }
                _ = poster.half(isDown: false, at: point, on: window, .tagged, .hid, owner: session.pid)
                let up = await session.waitFor(from: mark, timeout: 1) {
                    $0.kind == "event" && $0.string("at") == "canvas" && $0.string("type") == "leftMouseUp" && $0.string("win") == "A"
                }
                poster.restorePointer()
                let changes = focusChanges(since: mark)
                var outcome = Outcome(metrics: ["received": 1, "focusChanges": changes, "frontChanged": 0])
                if up == nil { outcome.failed["received"] = 0 }
                if changes > 0 { outcome.failed["focusChanges"] = changes }
                if !targetIsFront { outcome.failed["frontChanged"] = 1 }
                return outcome
            }
        }
    }

    private func fullScreen(_ tally: inout Tally) async {
        for isFull in [false, true] {
            var isReady = targetIsFront
            if isFull {
                let mark = session.mark
                let reply = await session.request(["cmd": "fullscreen", "win": "A", "on": true])
                isReady = reply?.bool("ok") == true
                if isReady {
                    isReady = await session.waitFor(from: mark, timeout: 8) { $0.kind == "fullscreen" && $0.bool("on") == true } != nil
                }
            }
            _ = await readyPrompt()
            let holds = promptHolds.merging(["windowReady": isReady]) { $1 }
            await trial("14", isFull ? "full screen" : "other app", holds: holds, &tally) {
                guard let screen = stage.promptPanel?.screen else { return Outcome(notMeasured: ["cursorsDrawn": "no prompt"]) }
                let isPlaced = await spreadCursors(over: Self.globalFrame(screen.frame))
                let shots = await OverlayShots.take(isFull ? "case14-full" : "case14-other", target: session.pid, log: log)
                guard !shots.isEmpty else { return Outcome(notMeasured: ["cursorsDrawn": "no screenshot"]) }
                guard let drawn = drawnCursors(shots) else { return Outcome(notMeasured: ["cursorsDrawn": "it is not certain where a picture begins"]) }
                let promptShown = stage.promptPanel.map { $0.isOnActiveSpace && $0.occlusionState.contains(.visible) } ?? false
                var outcome = Outcome(metrics: ["cursorsDrawn": Double(drawn), "promptShown": 1], detail: ["placed": isPlaced])
                // The prompt may cover one of the quarters, and it belongs above the cursors.
                if !isPlaced || drawn < 3 { outcome.failed["cursorsDrawn"] = Double(drawn) }
                if !promptShown { outcome.failed["promptShown"] = 0 }
                return outcome
            }
            if isFull, isReady {
                let mark = session.mark
                _ = await session.request(["cmd": "fullscreen", "win": "A", "on": false])
                _ = await session.waitFor(from: mark, timeout: 8) { $0.kind == "fullscreen" && $0.bool("on") == false }
            }
        }
    }

    private func displayLink(_ tally: inout Tally) async {
        await dropQuestion()
        guard let screen = NSScreen.screens.first else { return }
        let area = Self.globalFrame(screen.visibleFrame)
        stage.directory.frames[stage.windows[0]] = area
        await stage.moveCursor(0, to: WindowPoint(x: 100, y: 100))
        for x in [600.0, 100.0] {
            let isResting = await OverlayStage.wait(2) { self.stage.isAtRest }
            let isAllowed = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            await trial("16", holds: ["atRest": isResting, "motionAllowed": isAllowed], &tally) {
                let move = Task { await stage.moveCursor(0, to: WindowPoint(x: x, y: 300)) }
                let ran = await OverlayStage.wait(1) { self.stage.overlay.activity.displayLinks == 1 }
                await move.value
                let rested = await OverlayStage.wait(2) { self.stage.isAtRest }
                var outcome = Outcome(metrics: ["linkWhileMoving": 1, "atRestAfterwards": 1])
                if !ran { outcome.failed["linkWhileMoving"] = 0 }
                if !rested { outcome.failed["atRestAfterwards"] = 0 }
                return outcome
            }
        }
    }

    // MARK: The menu (19, 22)

    private func lateRelease(_ tally: inout Tally) async {
        await dropQuestion()
        for opensMenu in [true, false] {
            await trial("19", opensMenu ? "menu" : "refresh", holds: ["noWarningYet": stage.warnings == 0], &tally) {
                await stage.getStuck()
                var outcome = Outcome(metrics: ["warningShown": 1, "warningGone": 1])
                if await !OverlayStage.wait(1, until: { self.stage.warnings == 1 }) { outcome.failed["warningShown"] = 0 }
                guard await stage.letReleasesReturn() else {
                    outcome.notMeasured["warningGone"] = "the release did not return"
                    return outcome
                }
                if opensMenu {
                    guard await stage.openMenu() else {
                        outcome.notMeasured["warningGone"] = "the menu did not open"
                        return outcome
                    }
                } else {
                    stage.overlay.refresh()
                }
                let isGone = await OverlayStage.wait(1) { self.stage.warnings == 0 }
                if opensMenu { _ = await stage.closeMenu() }
                if !isGone { outcome.failed["warningGone"] = 0 }
                return outcome
            }
        }
    }

    /// A question that ends without an approval makes a program wait, however it ends, so the harness
    /// withdraws it. A denial needs the hand of a person.
    private func heldPrograms(_ tally: inout Tally) async {
        await dropQuestion()
        let apps = [
            ConnectingApp(signer: .apple(identifier: "com.example.first"), claimedName: "First", path: "/tmp/first"),
            ConnectingApp(signer: .team(identifier: "com.example.second", team: "EXAMPLE001"), claimedName: "Second", path: "/tmp/second"),
        ]
        await trial("22", holds: ["noPrompt": stage.promptPanel == nil, "noneHeld": stage.heldItems.isEmpty], &tally) {
            for app in apps where await !showAndWithdraw(app) { return Outcome(notMeasured: ["promptsWhileHeld": "no first prompt"]) }
            var prompts = 0
            for app in apps {
                let answer = Task { await stage.overlay.prompts.askToConnect(app, within: .seconds(60)) }
                if await OverlayStage.wait(Self.promptWait, until: { self.stage.promptPanel != nil }) { prompts += 1 }
                answer.cancel()
                if await answer.value != .onHold { prompts += 1 }
            }
            var outcome = Outcome(metrics: ["promptsWhileHeld": 0, "listed": 2, "choiceShown": 1, "promptsAfterChoice": 1])
            if prompts > 0 { outcome.failed["promptsWhileHeld"] = Double(prompts) }
            // What was already missed stays a failure, whatever cannot be measured after it.
            guard await stage.openMenu() else {
                outcome.notMeasured["listed"] = "the menu did not open"
                return outcome
            }
            let listed = stage.heldItems
            _ = await OverlayShots.take("case22-held", target: session.pid, log: log)
            _ = await stage.closeMenu()
            let isComplete = zip(listed, apps).allSatisfy { item, app in
                !item.title.isEmpty && item.subtitle?.contains(app.claimedName!) == true && item.subtitle?.contains(app.path!) == true
            }
            guard listed.count == 2, isComplete else {
                outcome.failed["listed"] = Double(listed.count)
                return outcome
            }
            NSApp.sendAction(listed[0].action!, to: listed[0].target, from: listed[0])
            guard await stage.openMenu() else {
                outcome.notMeasured["choiceShown"] = "the menu did not open"
                return outcome
            }
            let now = stage.heldItems
            _ = await OverlayShots.take("case22-chosen", target: session.pid, log: log)
            _ = await stage.closeMenu()
            if now.count != 2 || now[0].state != .on || now[0].isEnabled || !now[1].isEnabled { outcome.failed["choiceShown"] = 0 }
            let shown = [await showAndWithdraw(apps[1]), await showAndWithdraw(apps[0]), await showAndWithdraw(apps[0])]
            if shown != [false, true, false] { outcome.failed["promptsAfterChoice"] = Double(shown.count { $0 }) }
            return outcome
        }
    }

    /// Longer than the gap that the app keeps after the prompt before.
    private static let promptWait = 0.7

    /// Whether a connection of this program brought up a prompt.
    private func showAndWithdraw(_ app: ConnectingApp) async -> Bool {
        let answer = Task { await stage.overlay.prompts.askToConnect(app, within: .seconds(60)) }
        let isShown = await OverlayStage.wait(Self.promptWait) { self.stage.promptPanel != nil }
        answer.cancel()
        _ = await answer.value
        return isShown
    }
}
