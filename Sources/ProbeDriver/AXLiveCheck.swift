import Foundation
import SeatCore
import ApplicationServices
import SeatCore
import SystemKit
@_spi(ContentCase) import AXDriver

/// `ax-live --self-check`: the bounds against rounds and events that were planted with a fault.
@MainActor
enum AXLiveCheck {
    static func run() async -> Int32 {
        var failed = 0, count = 0
        func check(_ name: String, _ holds: Bool) {
            count += 1
            if !holds { failed += 1 }
            Run.say("\(holds ? "ok" : "FAILED"): \(name)")
        }

        let done = Events.Answer(isDone: true, isClean: true, receipt: "done")
        func refused(_ refusal: Refusal) -> Events.Answer { Events.Answer(refusal: refusal, receipt: "refused") }
        func event(_ kind: String, _ fields: [String: Any] = [:]) -> ProbeEvent {
            ProbeEvent(index: 0, fields: fields.merging(["ev": kind]) { $1 })
        }
        // As ProbeTarget reports while ProbeDriver is in front: no key window, B the main one.
        let state = event("state", ["active": false, "frontmostPid": 100, "key": "none", "main": "B", "pid": 300])
        let driver: pid_t = 7
        func around(
            _ events: [ProbeEvent] = [], after: ProbeEvent? = state, moved: Bool = false, main: (String?, String?) = ("B", "B")
        ) -> AXLive.Around {
            AXLive.Around(
                events[...], before: state, after: after, main: main,
                pointer: (CGPoint(x: 5, y: 5), CGPoint(x: moved ? 6 : 5, y: 5)), driver: driver)
        }
        func judge(_ scenario: AXLive.Scenario, _ rounds: [AXLive.Round], late: Int = 0, _ around: AXLive.Around) -> AXLive.Verdict {
            AXLive.judge(scenario, rounds, late: late, around: around)
        }
        func batch(_ round: AXLive.Round) -> [AXLive.Round] { Array(repeating: round, count: 5) }

        // A press: exactly one action of the button in ProbeTarget for each, and the receipt says done.
        let press = AXLive.Round(answer: done, actions: 1)
        check("five presses, each logged once, pass", judge(.press, batch(press), around()).passes)
        var lost = batch(press)
        lost[2].actions = 0
        let lostVerdict = judge(.press, lost, around())
        check("a press that was done but never logged fails and is named", !lostVerdict.passes && lostVerdict.metrics["lost"] == 1
            && lostVerdict.wrong == [3])
        var doubled = batch(press)
        doubled[1].actions = 2
        let doubledVerdict = judge(.press, doubled, around())
        check("a press that was logged twice fails and is named", !doubledVerdict.passes && doubledVerdict.metrics["doubled"] == 1
            && doubledVerdict.metrics["lost"] == 0)
        check("an action that arrives after its round fails", !judge(.press, batch(press), late: 1, around()).passes)
        var uncertain = batch(press)
        uncertain[4].answer = Events.Answer(isClean: true, receipt: "uncertain")
        check("a receipt that is not done fails", !judge(.press, uncertain, around()).passes)
        var disturbed = batch(press)
        disturbed[0].answer.isClean = false
        check("a report that names a disturbance nobody saw fails", !judge(.press, disturbed, around()).passes)
        check("a batch without a round fails", !judge(.press, [], around()).passes)

        // What the person sees: the application in front, its key window and the pointer.
        let activated = event("active", ["isActive": true]), other = event("otherActivation", ["pid": 55])
        let own = event("otherActivation", ["pid": Int(driver)]), key = event("key", ["win": "A", "isKey": true])
        check("nothing changed is calm", around().isCalm && around([own]).isCalm)
        for (name, found) in [
            ("an activation of ProbeTarget", around([activated])), ("an activation of another application", around([other])),
            ("a change of the key window", around([key])),
            ("another application in front when read back", around(after: event("state", ["frontmostPid": 200, "key": "B"]))),
            ("another key window when read back", around(after: event("state", ["frontmostPid": 100, "key": "A"]))),
            ("another main window when read back", around(main: ("B", "A"))),
            ("a main window that cannot be read back", around(main: ("B", nil))),
            ("a main window that was not known before", around(main: (nil, nil))),
            ("no answer of ProbeTarget at the end", around(after: nil)), ("a pointer that moved", around(moved: true)),
        ] {
            check("\(name) fails an otherwise right batch", !found.isCalm && !judge(.press, batch(press), found).passes)
        }
        check("the metrics name what changed",
              judge(.press, batch(press), around([activated, key], moved: true)).metrics.filter { $0.value > 0 }.keys.sorted()
                == ["actions", "activations", "done", "keyChanges", "pointerMoved", "right", "rounds"])

        // Run 16 (commit 1e4e5d2), press-50-logs/ax-live-1.jsonl: the line that skipped batch 1 because of keyIsB. It holds only booleans;
        // ProbeTarget behind ProbeDriver reports no key window, as AppKit has it, so the key window reported there is "none".
        let logged = #"{"preconditions":{"driverInFront":true,"driverOverB":true,"isWindowOfThisRun":true,"keyIsB":false,"mainIsB":true,"targetInactive":true},"sub":"press","type":"skip","variant":"batch 1"}"#
        let loggedHolds = ((try? JSONSerialization.jsonObject(with: Data(logged.utf8))) as? [String: Any])?["preconditions"] as? [String: Bool] ?? [:]
        let looked = loggedHolds.filter { $0.key != "keyIsB" }
        check("run 16 failed only at the key window of B, which ProbeTarget cannot have behind ProbeDriver",
              loggedHolds.filter { !$0.value }.keys.sorted() == ["keyIsB"] && state.string("key") == "none" && state.string("key") != "B")
        let started = AXLive.behindHolds(looked, state: state)
        check("with the reports of run 16 the batch starts: nothing is asked that did not hold",
              AXLive.unmet(started, state: state, main: "B", driver: 100).isEmpty && started["keyIsB"] == nil)
        check("the same reports leave the batch calm when ProbeTarget stays behind", around().isCalm)
        let active = event("state", ["active": true, "frontmostPid": 300, "key": "B", "main": "B", "pid": 300])
        let woken = AXLive.unmet(AXLive.behindHolds(looked.merging(["driverInFront": false, "targetInactive": false, "mainIsB": false]) { $1 }, state: active),
                                 state: active, main: "A", driver: 100)
        check("a ProbeTarget that came to the front is refused, and the log names what was asked and what was found",
              woken["targetHasNoKeyWindow"] == ["asked": "key window none", "found": "key window B"]
                && woken["driverInFront"] == ["asked": "front pid 100", "found": "front pid 300"]
                && woken["targetInactive"] == ["asked": "not active, not in front", "found": "active true, front pid 300"]
                && woken["mainIsB"] == ["asked": "main window B", "found": "main window A"] && woken.count == 4)
        check("a main window that cannot be read is named as not reported",
              AXLive.unmet(["mainIsB": false], state: state, main: nil)["mainIsB"]?["found"] == "main window not reported")

        // A text: the field holds exactly what was sent, and nothing is pressed or typed as a key.
        let text = AXLive.Round(answer: done, textHolds: true)
        check("five insertions that the field holds pass", judge(.text, batch(text), around()).passes)
        var wrong = batch(text)
        wrong[3].textHolds = false
        let wrongVerdict = judge(.text, wrong, around())
        check("a field with another text fails and is named", !wrongVerdict.passes && wrongVerdict.metrics["wrongText"] == 1 && wrongVerdict.wrong == [4])
        var unread = batch(text)
        unread[0].textHolds = nil
        check("a field that was not read fails", !judge(.text, unread, around()).passes)
        var typed = batch(text)
        typed[1].keys = 1
        check("a key event in ProbeTarget fails", !judge(.text, typed, around()).passes && judge(.text, typed, around()).metrics["keysInTarget"] == 1)
        var pressed = batch(text)
        pressed[1].actions = 1
        check("a press while a text was inserted fails", !judge(.text, pressed, around()).passes)
        check("a text that was not done fails",
              !judge(.text, [AXLive.Round(answer: Events.Answer(isClean: true, receipt: "uncertain"), textHolds: true)], around()).passes)

        // An element that was replaced after observe: stale, and nothing pressed.
        let stale = AXLive.Round(answer: refused(.staleElement))
        check("five refusals as staleElement with nothing pressed pass", judge(.replaced, batch(stale), around()).passes)
        var onReplaced = batch(stale)
        onReplaced[2] = AXLive.Round(answer: done, actions: 1)
        let replacedVerdict = judge(.replaced, onReplaced, around())
        check("a press on the replaced element fails and is named", !replacedVerdict.passes
            && replacedVerdict.metrics["pressedOnReplaced"] == 1 && replacedVerdict.metrics["notStale"] == 1 && replacedVerdict.wrong == [3])
        var falseDone = batch(stale)
        falseDone[0] = AXLive.Round(answer: done)
        check("a receipt done for the replaced element without a press fails", !judge(.replaced, falseDone, around()).passes)
        var elsewhere = batch(stale)
        elsewhere[0] = AXLive.Round(answer: refused(.otherControl))
        check("another refusal for the replaced element fails", !judge(.replaced, elsewhere, around()).passes)
        var pressedAnyway = batch(stale)
        pressedAnyway[4].actions = 1
        check("a press that was logged although the receipt refused fails", !judge(.replaced, pressedAnyway, around()).passes)

        // The target is in the application in front: refused as the driver promises for a window that is not the main one.
        let promised = AXLive.Round(answer: refused(.commandGoesElsewhere))
        check("five refusals as commandGoesElsewhere with nothing pressed pass", judge(.sameApp, batch(promised), around()).passes)
        for (name, round) in [
            ("a press that was done", AXLive.Round(answer: done, actions: 1)),
            ("a receipt done without a press", AXLive.Round(answer: done)),
            ("a refusal as staleElement", AXLive.Round(answer: refused(.staleElement))),
            ("a refusal as wouldDivertHumanInput", AXLive.Round(answer: refused(.wouldDivertHumanInput))),
            ("a refusal that was followed by a press", AXLive.Round(answer: refused(.commandGoesElsewhere), actions: 1)),
        ] {
            var rounds = batch(promised)
            rounds[2] = round
            let found = judge(.sameApp, rounds, around())
            check("\(name) fails in the application in front", !found.passes && found.wrong == [3])
        }
        check("the key window of the person changing fails the refusals", !judge(.sameApp, batch(promised), around([key])).passes)

        // Where a round ended in the checks of the driver, so that a refusal can be traced.
        let traced = Events.Answer(refusal: .staleElement, receipt: "refused", trail: [
            EventTrail.Step(check: .checkTarget, role: nil, after: .milliseconds(2)),
            EventTrail.Step(check: .checkChildren, role: "AXCell", after: .milliseconds(3)),
        ])
        var refusedAsStale = batch(promised)
        refusedAsStale[1] = AXLive.Round(answer: traced)
        let tracedVerdict = judge(.sameApp, refusedAsStale, around())
        check("a round that was refused as staleElement names the check it ended at",
              !tracedVerdict.passes && tracedVerdict.endedAt == ["checkChildren AXCell": 1]
                && tracedVerdict.firstSteps == ["checkTarget 2.0", "checkChildren AXCell 3.0"])
        check("a batch that is right names none", judge(.sameApp, batch(promised), around()).endedAt.isEmpty)

        // What is counted in ProbeTarget.
        let action = event("action", ["win": "B", "control": "button"])
        let counted = [
            action, event("action", ["win": "A", "control": "button"]), event("action", ["win": "B", "control": "table", "value": 1]),
            event("event", ["type": "keyDown"]), event("event", ["type": "keyUp"]), event("event", ["type": "leftMouseDown"]), action,
        ]
        check("only actions of the button of B count as presses", AXLive.actions(in: counted[...]) == 2)
        check("only key events count as keys", AXLive.keys(in: counted[...]) == 2)

        check("50 presses unless told otherwise", AXLive.parse(["--press"]) == .press(50) && AXLive.parse(["--text"]) == .text(50))
        check("20 refusals unless told otherwise", AXLive.parse(["--replaced"]) == .replaced(20) && AXLive.parse(["--same-app"]) == .sameApp(20))
        check("500 presses and texts, 200 refusals", AXLive.parse(["--press", "500"]) == .press(500)
            && AXLive.parse(["--text", "500"]) == .text(500) && AXLive.parse(["--replaced", "200"]) == .replaced(200)
            && AXLive.parse(["--same-app", "200"]) == .sameApp(200))
        for bad in [[], ["--press", "0"], ["--press", "501"], ["--text", "501"], ["--replaced", "201"], ["--same-app", "x"], ["--clicks", "5"],
                    ["--press", "5", "6"]] {
            check("refuses \(bad)", AXLive.parse(bad) == nil)
        }
        check("batches of 50 and the rest", AXLive.sizes(of: 50) == [50] && AXLive.sizes(of: 120) == [50, 50, 20]
            && AXLive.sizes(of: 500) == Array(repeating: 50, count: 10) && AXLive.sizes(of: 7) == [7])

        // ax-live --windows: when accessibility and the driver show the windows. Run 14 and 16 showed 0 windows with error 0 at first.
        func series(raw: Double?, driver: Double?) -> [AXLiveWindows.Sample] {
            (0...50).map { step in
                let ms = Double(step) * 100
                return AXLiveWindows.Sample(
                    ms: ms, isRawReady: raw.map { ms >= $0 } ?? false, isDriverReady: driver.map { ms >= $0 } ?? false, detail: [:])
            }
        }
        check("accessibility with no window and no error is not ready", !AXLiveWindows.Raw().isReady)
        check("both windows and a button in B are ready",
              AXLiveWindows.Raw(titles: ["A", "B", "C"], button: "Command").isReady)
        check("windows without the button, or a button without window B, are not ready",
              !AXLiveWindows.Raw(titles: ["A", "B", "C"]).isReady && !AXLiveWindows.Raw(titles: ["A", "C"], button: "Command").isReady)
        for (name, raw, driver, found) in [
            ("both at the first look", 0.0, 0.0, AXLiveWindows.Finding.immediate),
            ("both at 2800 ms, as the harness found them in run 16", 2800, 2800, .targetLate),
            ("accessibility at 600 ms and the driver 100 ms later", 600, 700, .targetLate),
            ("the driver before accessibility", 800, 200, .targetLate),
            ("the driver just within the slack", 800, 1100, .targetLate),
            ("the driver beyond the slack", 800, 1200, .driverLate),
            ("accessibility without the driver", 800, nil, .driverLate),
            ("neither within 5 s", nil, nil, .neverRead),
            ("the driver without accessibility", nil, 500, .neverRead),
        ] as [(String, Double?, Double?, AXLiveWindows.Finding)] {
            check("\(name): \(found)", AXLiveWindows.finding(series(raw: raw, driver: driver)).finding == found)
        }
        check("only a harness that asked too early, or at once, is fine",
              AXLiveWindows.Finding.immediate.isFine && AXLiveWindows.Finding.targetLate.isFine
                && !AXLiveWindows.Finding.driverLate.isFine && !AXLiveWindows.Finding.neverRead.isFine)
        let timed = AXLiveWindows.finding(series(raw: 2800, driver: 2900))
        check("the times are those of the first sample that was ready", timed.rawMs == 2800 && timed.driverMs == 2900)

        // ax-live --dry: what each case has to show, and how a finding is logged.
        func finding(_ check: String, _ refusal: ActionError, part: EventTrail.Part? = nil, unread: [DryFinding.Unread] = []) -> DryFinding {
            DryFinding(look: 1, check: check, refusal: refusal, role: "AXButton", part: part, unread: unread)
        }
        let staleRefusal = ActionError.notDispatched(.staleElement), goesElsewhere = ActionError.notDispatched(.commandGoesElsewhere)
        check("press and text pass when nothing refuses", AXLiveDry.holds([], .nothing))
        check("press and text fail when one check would refuse", !AXLiveDry.holds([finding("checkItem", staleRefusal, part: .unreadLabel)], .nothing))
        check("replaced passes with staleElement first at checkPath",
              AXLiveDry.holds([finding("checkPath", staleRefusal), finding("askPerson", goesElsewhere)], .refusal(staleRefusal, at: ["outsideOfTabBar", "checkPath"])))
        check("replaced passes with staleElement first at the tab bar, where a button directly in the window is noticed",
              AXLiveDry.holds([finding("outsideOfTabBar", staleRefusal), finding("checkPath", staleRefusal)], .refusal(staleRefusal, at: ["outsideOfTabBar", "checkPath"])))
        check("replaced fails when the tab bar says noAnswer for an element that is gone",
              !AXLiveDry.holds([finding("outsideOfTabBar", .notDispatched(.noAnswer)), finding("checkPath", staleRefusal)], .refusal(staleRefusal, at: ["outsideOfTabBar", "checkPath"])))
        check("replaced fails when nothing refuses", !AXLiveDry.holds([], .refusal(staleRefusal, at: ["outsideOfTabBar", "checkPath"])))
        check("replaced fails when staleElement comes from another check",
              !AXLiveDry.holds([finding("checkItem", staleRefusal, part: .unreadLabel)], .refusal(staleRefusal, at: ["outsideOfTabBar", "checkPath"])))
        check("replaced fails when another refusal comes first",
              !AXLiveDry.holds([finding("askPerson", goesElsewhere), finding("checkPath", staleRefusal)], .refusal(staleRefusal, at: ["outsideOfTabBar", "checkPath"])))
        check("same-app passes with commandGoesElsewhere first at askPerson",
              AXLiveDry.holds([finding("askPerson", goesElsewhere)], .refusal(goesElsewhere, at: ["askPerson"])))
        check("same-app fails with the unread label that run 18 showed",
              !AXLiveDry.holds([finding("checkItem", staleRefusal, part: .unreadLabel), finding("askPersonCommands", goesElsewhere)], .refusal(goesElsewhere, at: ["askPerson"])))
        check("the other windows only list", AXLiveDry.holds([finding("checkItem", staleRefusal)], .listOnly) && AXLiveDry.holds([], .listOnly))
        let element = AXElement(AXUIElementCreateApplication(1))
        let row = AXLiveDry.row(
            finding("checkItem", staleRefusal, part: .unreadLabel, unread: [.init(part: "unreadLabel", path: "AXWindow/AXGroup/AXScrollArea", element: element)]),
            origins: { _ in ["label @ labelled"] })
        check("a finding is logged with its check, role, part, the place in the tree and where it was made unread",
              row["check"] as? String == "checkItem" && row["role"] as? String == "AXButton" && row["part"] as? String == "unreadLabel"
                && (row["unread"] as? [[String: Any]])?.first?["path"] as? String == "AXWindow/AXGroup/AXScrollArea"
                && (row["unread"] as? [[String: Any]])?.first?["origins"] as? [String] == ["label @ labelled"])
        check("no text of an app is in a logged finding", !"\(row)".contains("ax-live-dry"))
        check("the case is asked for by --dry only", AXLive.parse(["--dry"]) == nil)

        // Before round 1 the window has to look the same twice in a row.
        func settle(_ looks: [[String]?], over: Int = 100) async -> (looks: Int, isSettled: Bool) {
            var next = looks[...], asked = 0
            return await AXLiveSettle.wait(
                look: { next.popFirst() ?? nil }, pause: {}, isOver: { asked += 1; return asked >= over })
        }
        let fifteen = ["AXWindow ", "AXButton Press", "AXGroup "], sixteen = fifteen + ["AXGroup "]
        let settledTwice = await settle([fifteen, fifteen])
        check("two equal looks settle the window at once", settledTwice.isSettled && settledTwice.looks == 2)
        let late = await settle([fifteen, sixteen, sixteen])
        check("a part that comes between two looks does not settle the window until it is there", late.isSettled && late.looks == 3)
        let grows = await settle([fifteen, sixteen, fifteen, sixteen, fifteen, sixteen], over: 5)
        check("a window that keeps changing never settles, and the wait ends", !grows.isSettled && grows.looks == 5)
        let unreadLooks = await settle([nil, nil, fifteen, nil, fifteen, fifteen])
        check("a look that could not read is equal to nothing", unreadLooks.isSettled && unreadLooks.looks == 6)
        check("a window that could not be read at all never settles", !(await settle([nil, nil, nil], over: 3)).isSettled)

        Run.say("ax-live self-check: \(count - failed) of \(count) checks passed")
        return failed == 0 ? ExitCode.ok : ExitCode.failure
    }
}
