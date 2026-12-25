import Foundation
import SeatCore
import SystemKit

/// `events --self-check`: its bounds against a simulated ProbeTarget behind another application.
@MainActor
enum EventsCheck {
    static func run() async -> Int32 {
        var failed = 0, count = 0
        func check(_ name: String, _ holds: Bool) {
            count += 1
            if !holds { failed += 1 }
            Run.say("\(holds ? "ok" : "FAILED"): \(name)")
        }
        let good = Events.Answer(isDone: true, isClean: true, isByEvents: true)
        func attempt(
            _ answer: Events.Answer = good, _ change: (SimulatedTarget) -> Void = { _ in }
        ) async -> (outcome: FocusOutcome, missed: Set<String>) {
            let target = SimulatedTarget()
            target.active = false
            target.isBehindOther = true
            target.acceptsFirstMouse = true
            change(target)
            var missed: Set<String> = []
            let outcome = await FocusTrial(
                stage: target, hands: target, before: target.state(), spot: target.spot, server: target, miss: { missed.formUnion($0.keys) }
            ).clickThroughEngine(onButton: false) {
                _ = await target.click(FocusShape(acceptsFirstMouse: true), at: target.spot)
                return answer
            }
            return (outcome, missed)
        }
        let clean = await attempt()
        check("one delivered click that disturbs nothing passes", clean.outcome.pass && clean.missed.isEmpty)
        for (name, metric, change) in [
            ("a click delivered twice", "deliveries", { $0.doubles = true }),
            ("a click that never arrived", "deliveries", { $0.dropsClicks = true }),
            ("a click that the view refused", "deliveries", { $0.acceptsFirstMouse = false }),
            ("a click in another window", "elsewhere", { $0.clicksLandInA = true }),
            ("an activation", "activations", { $0.clickActivates = true }),
            ("a late activation", "activations", { $0.activatesLate = 0.1 }),
            ("a front that is lost late", "frontLost", { $0.losesFrontLate = 0.3 }),
            ("a window that passes one of another application", "passedWindows", { $0.clickPassesOther = true }),
        ] as [(String, String, (SimulatedTarget) -> Void)] {
            let bad = await attempt(good, change)
            check("\(name) fails", !bad.outcome.pass && bad.missed.contains(metric))
        }
        for (name, metric, change) in [
            ("a receipt that is not done", "done", { $0.isDone = false }),
            ("a receipt that names a disturbance nobody saw", "clean", { $0.isClean = false }),
            ("a pause without a cause", "paused", { $0.isPaused = true }),
            ("a click by another way than events", "byEvents", { $0.isByEvents = false }),
        ] as [(String, String, (inout Events.Answer) -> Void)] {
            var answer = good
            change(&answer)
            let bad = await attempt(answer)
            check("\(name) fails", !bad.outcome.pass && bad.missed == [metric])
        }

        func event(_ type: String, _ window: String) -> ProbeEvent {
            ProbeEvent(index: 0, fields: ["ev": "event", "type": type, "win": window, "at": "app", "tagged": true])
        }
        let action = ProbeEvent(index: 0, fields: ["ev": "action", "control": "button", "win": "B"])
        func onButton(_ events: [ProbeEvent]) -> [String: Double] {
            let target = SimulatedTarget()
            let facts = FocusFacts(events[...], before: target.state(), spot: target.spot, now: 0)
            return FocusTrial.metrics(facts, events[...], onButton: true, good)
        }
        func passes(_ metrics: [String: Double]) -> Bool { FocusTrial.wantedOfEngine.allSatisfy { metrics[$0.key] == $0.value } }
        check("one action of the button passes", passes(onButton([event("leftMouseDown", "B"), action])))
        check("a press on the button without its action fails", !passes(onButton([event("leftMouseDown", "B")])))
        check("two actions of the button fail", !passes(onButton([event("leftMouseDown", "B"), action, action])))
        check("a release that arrives without a window fails", !passes(onButton([event("leftMouseDown", "B"), action, event("leftMouseUp", "none")])))

        func sameApp(_ last: Events.Answer, _ events: [ProbeEvent] = [], key: String = "A") -> (passes: Bool, endings: [String: Int]) {
            let answers = [Events.Answer(refusal: .noBackend), Events.Answer(refusal: .noBackend), last]
            let found = Events.judge(answers, of: 3, events[...], key: key)
            return (found.passes, found.endings)
        }
        let notOffered = Events.Answer(refusal: .noBackend)
        check("in the application of the person, clicks that no driver offers pass",
              sameApp(notOffered).passes && sameApp(notOffered).endings == ["noBackend": 3])
        for other in [Refusal.staleElement, .commandGoesElsewhere, .otherControl, .wouldDivertHumanInput] {
            check("one that is refused there as \(other) fails, and the log has the reason",
                  !sameApp(Events.Answer(refusal: other)).passes && sameApp(Events.Answer(refusal: other)).endings == ["noBackend": 2, "\(other)": 1])
        }
        check("one that is done there fails", !sameApp(Events.Answer(isDone: true, receipt: "done")).passes)
        check("an event that arrives there fails", !sameApp(notOffered, [event("leftMouseDown", "B")]).passes)
        check("a key window that changed there fails", !sameApp(notOffered, key: "B").passes)

        let cycle = Events.Turn.cycle
        check("a cycle has 20 clicks, 12 on the canvas and 8 on the button",
              cycle.count == 20 && cycle.count { $0.place == .button } == 8 && cycle.count(where: \.isFirst) == 4)
        check("a button is never the first click, because its window has to be the main one", !cycle.contains { $0.isFirst && $0.place == .button })
        check("40 clicks into another application unless told otherwise", Events.parse(["--other-app"]) == .otherApp(40))
        for (uncovered, covered, isDisturbed, result) in [
            (5, 5, false, .both), (5, 0, false, .onlyUncovered), (5, 1, false, .undecided), (4, 0, false, .undecided), (0, 0, false, .undecided),
            (4, 5, false, .undecided), (5, 5, true, .undecided), (5, 0, true, .undecided),
        ] as [(Int, Int, Bool, Events.CoverResult)] {
            check("\(uncovered) of 5 uncovered and \(covered) of 5 covered\(isDisturbed ? ", disturbed" : ""): \(result)",
                  Events.CoverResult(uncovered: uncovered, covered: covered, isDisturbed: isDisturbed) == result)
        }
        check("a click that was only refused goes on, one that disturbs ends the check",
              !Events.CoverResult.disturbs(["done": 0, "deliveries": 0, "clean": 0]) && !Events.CoverResult.disturbs(["deliveries": 1])
                && ["activations", "passedWindows", "frontLost", "elsewhere", "paused"].allSatisfy { Events.CoverResult.disturbs([$0: 1]) }
                && Events.CoverResult.disturbs(["deliveries": 2]))
        let refused = Events.Answer(trail: [
            EventTrail.Step(check: .askPoint, role: nil, after: .milliseconds(2)),
            EventTrail.Step(check: .whatIsThere, role: "AXWindow", after: .microseconds(3500)),
        ])
        check("the log names the check that refused, with its times",
              refused.endedAt == "whatIsThere AXWindow" && refused.steps == ["askPoint 2.0", "whatIsThere AXWindow 3.5"]
                && Events.Answer().endedAt == "before the driver looked")
        check("the check with and without a window over the target",
              Events.parse(["--cover-check"]) == .coverCheck && Events.parse(["--cover-check", "5"]) == nil)
        check("200 refusals", Events.parse(["--same-app", "200"]) == .sameApp(200))
        for bad in [[], ["--other-app", "0"], ["--other-app", "201"], ["--other-app", "x"], ["--clicks", "5"], ["--other-app", "5", "6"]] {
            check("refuses \(bad)", Events.parse(bad) == nil)
        }
        Run.say("events self-check: \(count - failed) of \(count) checks passed")
        return failed == 0 ? ExitCode.ok : ExitCode.failure
    }
}
