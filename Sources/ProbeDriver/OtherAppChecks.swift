import Foundation

/// `other-app-gate --self-test`: its trials against a simulated ProbeTarget behind another application.
@MainActor
enum OtherAppChecks {
    static func run() async -> Int32 {
        var failed = 0, count = 0
        func check(_ name: String, _ holds: Bool) {
            count += 1
            if !holds {
                failed += 1
                Run.say("FAILED: \(name)")
            }
        }
        func attempt(
            _ one: OtherAppGate.Case, on target: SimulatedTarget = SimulatedTarget(), _ change: (SimulatedTarget) -> Void = { _ in }
        ) async -> (outcome: FocusOutcome, missed: Set<String>) {
            target.active = false
            target.isBehindOther = true
            target.acceptsFirstMouse = one.acceptsFirstMouse
            change(target)
            var missed: Set<String> = []
            let outcome = await one.perform(FocusTrial(
                stage: target, hands: target, before: target.state(), spot: one.place.flatMap { try? FocusSpot.find($0, in: SimulatedTarget.layout) } ?? target.spot,
                server: target,
                miss: one.isInformation ? nil : { missed.formUnion($0.keys) }))
            return (outcome, missed)
        }
        let click = OtherAppGate.Options.count
        let clean = await attempt(click)
        check("a delivered click that disturbs nothing passes", clean.outcome.pass && clean.missed.isEmpty)
        check("the log has the order of both lists", clean.outcome.detail["orders"] != nil)
        for (name, metric, change) in [
            ("a window that passes one of another application for a moment", "passedWindows", { $0.clickPassesOther = true }),
            ("an activation", "activations", { $0.clickActivates = true }),
            ("a swallowed click", "deliveries", { $0.acceptsFirstMouse = false }),
            ("a click delivered twice", "deliveries", { $0.doubles = true }),
            ("a click that never arrived", "deliveries", { $0.dropsClicks = true }),
        ] as [(String, String, (SimulatedTarget) -> Void)] {
            let bad = await attempt(click, change)
            check("\(name) fails", !bad.outcome.pass && bad.missed.contains(metric))
        }
        for (name, metric, time, change) in [
            ("a target that comes to the front 100 ms later", "activations", "activatedAfterMs", { $0.activatesLate = 0.1 }),
            ("a window that passes another application 200 ms later", "passedWindows", "passedAfterMs", { $0.passesLate = 0.2 }),
            ("a third application that takes the front for a moment 200 ms later", "frontLost", "frontLostSeenAfterMs",
             { $0.lendsFrontLate = 0.2 }),
            ("a third application that is in front 300 ms later", "frontLost", "frontLostSeenAfterMs", { $0.losesFrontLate = 0.3 }),
        ] as [(String, String, String, (SimulatedTarget) -> Void)] {
            let late = await attempt(click, change)
            check("\(name) fails the click", !late.outcome.pass && late.missed.contains(metric))
            check("\(name): the log has the time", (late.outcome.detail[time] as? Double).map { (100...600).contains($0) } == true)
        }
        let tardy = await attempt(click) { $0.clicksArriveAfter = 0.4 }
        check("a click that was reported as missed fails, also when it arrives later",
              tardy.missed.contains("deliveries") && !tardy.outcome.pass)
        let inside = await attempt(click) { $0.clickRaisesB = true }
        check("an order that changes only inside the target passes and is logged",
              inside.outcome.pass && (inside.outcome.detail["orders"] as? [String: Any])?["serverChanged"] as? Bool == true)
        let blind = await attempt(click) { $0.serverIsSilent = true }
        check("without the list of the window server nothing passes",
              !blind.outcome.pass && blind.missed.isEmpty && blind.outcome.notMeasured["passedWindows"] != nil)

        let repeats = OtherAppGate.Options.repeats, sameTarget = SimulatedTarget()
        var mains: [String?] = [], good = 0
        for one in repeats {
            mains.append(await sameTarget.mainWindow())
            if await attempt(one, on: sameTarget).outcome.pass { good += 1 }
        }
        check("three clicks in a row pass, the second and third into the main window", good == 3 && mains == ["A", "B", "B"])
        check("a second click that is swallowed fails", await attempt(repeats[1]) { $0.acceptsFirstMouse = false }.missed.contains("deliveries"))
        check("after a skip the clicks begin again with the first one",
              [0, 1, 2, 3, 4, 5].map { OtherAppGate.firstTurn(of: $0, repeats) } == [0, 0, 0, 3, 3, 3])
        check("cases that stand alone are repeated where they are", OtherAppGate.firstTurn(of: 4, OtherAppGate.Options.commands) == 4)

        let points = FocusSpot.Place.allCases.compactMap { try? FocusSpot.find($0, in: SimulatedTarget.layout).global }
        check("four corners inside the canvas and the middle of the button", points == [
            CGPoint(x: 182, y: 250), CGPoint(x: 558, y: 250), CGPoint(x: 182, y: 318), CGPoint(x: 558, y: 318), CGPoint(x: 202, y: 172),
        ])
        for one in OtherAppGate.Options.places {
            let hit = await attempt(one)
            check("\(one.name): a click there passes", hit.outcome.pass && hit.outcome.detail["fate"] as? String == "delivered")
            check("\(one.name): a swallowed click fails", await attempt(one) { $0.acceptsFirstMouse = false }.missed.contains("deliveries"))
            check("\(one.name): a click delivered twice fails", await attempt(one) { $0.doubles = true }.missed.contains("deliveries"))
        }
        check("a click that lands 5 points away fails", await attempt(OtherAppGate.Options.places[0]) { $0.offset = 5 }.missed.contains("deliveries"))

        let survey = OtherAppGate.Options.parse(["--part", "survey"])
        func named(_ sub: String, _ name: String) -> OtherAppGate.Case {
            survey!.cases.first { $0.sub == sub && $0.name == name }!
        }
        let lost = await attempt(named("variants", "plain")) { $0.dropsClicks = true }
        check("a case that informs and never arrived did not lose", lost.outcome.metrics["deliveries"] == nil)
        for (name, counts) in [("doubleClick", [1, 2]), ("rightClick", [1])] {
            let gesture = await attempt(named("variants", name))
            check("\(name): the canvas gets it whole", gesture.outcome.pass && gesture.outcome.detail["downCounts"] as? [Int] == counts)
            for (what, change) in [
                ("swallowed", { $0.acceptsFirstMouse = false }), ("delivered twice", { $0.doubles = true }),
                ("without its release", { $0.losesRelease = true }),
            ] as [(String, (SimulatedTarget) -> Void)] {
                check("\(name) \(what) is no delivery", await attempt(named("variants", name), change).outcome.metrics["deliveries"] == 0)
            }
            check("\(name) that never arrived did not lose",
                  await attempt(named("variants", name)) { $0.dropsClicks = true }.outcome.metrics["deliveries"] == nil)
        }
        check("a scroll without a window is no delivery", await attempt(named("variants", "scrollPlain")).outcome.metrics["deliveries"] == 0)
        check("a scroll that names its window arrives", await attempt(OtherAppGate.Options.scroll).outcome.pass)
        for name in ["button", "toolbar", "checkBox"] {
            let plain = await attempt(named("command", name))
            check("\(name): a command that goes to A is seen", plain.outcome.metrics["commandsInOtherWindow"] == 1 && !plain.outcome.pass)
            let main = await attempt(named("commandMainB", name))
            check("\(name): with B as the main window it stays in B", main.outcome.pass && main.missed.isEmpty)
            let refused = await attempt(named("commandMainB", name)) { $0.mainStays = true }
            check("\(name): B that did not become main is a failure", refused.missed.contains("mainIsB"))
            let failedCall = await attempt(named("command", name)) { $0.accessibilityFails = true }
            check("\(name): a press that failed says nothing about the command",
                  failedCall.outcome.metrics["pressed"] == 0 && failedCall.outcome.notMeasured["commandsInOtherWindow"] != nil)
        }

        check("a survey runs every case twice in one batch",
              survey.map { $0.planned == $0.cases.count * 2 && $0.planned <= 50 && $0.series == "survey" } == true)
        let counted = OtherAppGate.Options.parse(["--trials", "200"])
        check("a count is one case in batches of 50", counted.map { $0.cases == [click] && $0.planned == 50 && $0.series == "count" } == true)
        for bad in [["--part", "nothing"], ["--part"], ["--trials", "0"], ["--recipe", "x"]] {
            check("refuses \(bad.joined(separator: " "))", OtherAppGate.Options.parse(bad) == nil)
        }

        let ready = ProbeEvent(index: 0, fields: ["active": false, "frontmostPid": 9])
        func holds(_ state: ProbeEvent, _ windows: [Int]) -> [String: Bool] {
            OtherAppGate.preconditions(state, windows: windows, target: 1, cover: 100, b: 6, driver: 9)
        }
        check("ready behind the window of ProbeDriver", !holds(ready, [100, 5, 6]).values.contains(false))
        check("B in front of the window of ProbeDriver is not ready", holds(ready, [6, 100, 5])["driverOverB"] == false)
        let common = holds(ready, [100, 5, 6])
        check("a second click is not ready once A is the main window again",
              OtherAppGate.holds(common, for: repeats[1], main: "A")["bIsMain"] == false
                  && !OtherAppGate.holds(common, for: repeats[1], main: "B").values.contains(false))
        check("a first click does not ask for the main window", OtherAppGate.holds(common, for: click, main: "A") == common)
        let backAgain = OtherAppGate.preconditions(
            ready, windows: [100, 5, 6], target: 1, cover: 100, b: 6, driver: 9, cameForward: true)
        check("a target that came forward and went back between two trials is not ready", backAgain["targetInactive"] == false)
        check("after a trial that decides, nothing lost is repaired",
              !OtherAppGate.mayRepair(backAgain, decides: true) && OtherAppGate.mayRepair(backAgain, decides: false)
                  && OtherAppGate.mayRepair(holds(ready, [100, 5, 6]), decides: true))
        check("a third application in front is not ready",
              holds(ProbeEvent(index: 0, fields: ["active": false, "frontmostPid": 3]), [100, 5, 6])["driverInFront"] == false)

        let rules = (try? Data(contentsOf: URL(fileURLWithPath: "Gates/thresholds.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let subs = ((rules?["gates"] as? [String: Any])?[OtherAppGate.gate] as? [String: Any])?["subs"] as? [String: [String: Any]]
        for one in OtherAppGate.Options.survey + [click, OtherAppGate.Options.scroll] {
            let rule = subs?[one.sub] ?? [:], names = rule["trialsPerVariant"] as? [String: Int]
            check("\(one.sub) \(one.name): the variant that the checker wants", one.loggedVariant.map { names?[$0] != nil } ?? (names == nil))
            check("\(one.sub) \(one.name): the preconditions of the checker",
                  Set(OtherAppGate.holds(holds(ready, []), for: one, main: nil).keys) == Set(rule["preconditions"] as? [String] ?? []))
            let outcome = await attempt(one).outcome, metrics = rule["metrics"] as? [String: [String: Any]] ?? [:]
            check("\(one.sub) \(one.name): the gap between two readings is logged", outcome.metrics["longestGapMs"] != nil)
            let needed = Set(metrics.filter { $0.value["bounds"] != nil }.keys).union((rule["passRequires"] as? [String: Any] ?? [:]).keys)
            let written = Set(outcome.metrics.keys).union(outcome.notMeasured.keys)
            check("\(one.sub) \(one.name): the metrics of the checker",
                  !metrics.isEmpty && written.isSubset(of: metrics.keys) && needed.isSubset(of: written))
        }
        for sub in ["click", "repeatClick", "clickPlaces"] {
            let aside = subs?[sub]?["setAside"] as? [String: Any]
            check("\(sub): the longest gap that counts is that of the checker",
                  aside?["metric"] as? String == "longestGapMs" && aside?["above"] as? Double == OtherAppGate.longestGapThatCounts)
        }
        Run.say("other-app-gate self-test: \(count - failed) of \(count) checks passed")
        return failed == 0 ? ExitCode.ok : ExitCode.failure
    }
}
