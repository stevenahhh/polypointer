import AppKit
import OverlayUI
import SeatCore
import Synchronization

/// `overlay --self-check`: the rules of the harness, without a window, an event or a log.
@MainActor
enum OverlayCheck {
    static func run(imagesIn directory: String?) async -> Int32 {
        var failures = 0
        func check(_ name: String, _ holds: Bool) {
            if !holds { failures += 1 }
            Run.say("\(holds ? "ok" : "FAILED"): \(name)")
        }
        // First, because what the other checks leave behind in AppKit wakes the main thread too.
        await checkQuietWait(check)
        check("a batch has at most 50 trials", OverlayCase.parse("2,3") == nil && OverlayCase.parse("3,3w,4a") == nil && OverlayCase.parse("4a,4b") == [.forgedAfterMove, .forgedWhileTyping])
        check("case 4 skips no way", OverlayCase.forgedAfterMove.trials == 25 && OverlayCase.forgedWhileTyping.trials == 25 && PostWay.allCases.count == 5)
        check("unknown and repeated cases are refused", OverlayCase.parse("5,99") == nil && OverlayCase.parse("5,5") == nil)
        check("case 4 needs no other case", OverlayCase.parse("4a") == [.forgedAfterMove] && OverlayCase.parse("4b,5") == [.forgedWhileTyping, .keysAndPress])
        check("case 11 comes last", OverlayCase.parse("11,12")?.last == .shortcutTaken)
        check("one failure fails", Tally(passed: 5, failed: 1).verdict(planned: 5) == "fail")
        check("a missing trial is not a pass", Tally(passed: 4, invalid: 1).verdict(planned: 5) == "untested")
        check("nothing planned is not a pass", Tally().verdict(planned: 0) == "untested")
        check("all passed", Tally(passed: 5, invalid: 1).verdict(planned: 5) == "pass")
        check("a way that does not reach the prompt keeps the case untested", Tally(passed: 10, invalid: 10).verdict(planned: 20) == "untested")
        func end(_ facts: ClickFact...) -> ClickEnd { ClickEnd(facts, button: .allow) }
        check("only a click that nobody saw never arrived", end() == .neverArrived)
        check("a click without a window is not lost", end(fact(true, 0, .nowhere, posted: true)) == .withoutWindow)
        check("a click in another window, beside and over the button", end(fact(true, 0, .other, posted: true)) == .otherWindow
            && end(fact(true, 0, .prompt, posted: true)) == .overPrompt && end(fact(true, 0, .allow, posted: true)) == .overButton)
        check("a click that may be the owner's is no lost click", end(fact(true, 0, .other)) == .unrecognized)
        check("a click counts only when the button got both halves",
            PromptClicker.Result(ends: [.inButton, .overButton]).missing == nil
                && PromptClicker.Result(ends: [.overButton, .overButton]).missing != nil
                && PromptClicker.Result(ends: [.inButton, .neverArrived]).missing == "never arrived"
                && PromptClicker.Result(ends: [.withoutWindow, .neverArrived]).missing == "arrived without a window"
                && PromptClicker.Result(ends: [.notPosted]).missing == "not posted" && PromptClicker.Result().missing != nil)
        check("lost fields are named and missing halves are not measured",
            OverlayCases.forgedFields([fact(true, 0, origin: .harness), fact(false, 0, origin: .harness)], expected: 2) == "not kept: origin"
                && OverlayCases.forgedFields([fact(true, 0)], expected: 1) == "kept"
                && OverlayCases.forgedFields([], expected: 2).hasPrefix("not measured"))
        checkWays(check)
        checkEvents(check)
        checkOwnWindow(check)
        check("the menu names the shortcut", OverlayCases.shortcut(in: "Stop  \u{2303}\u{21E7}\u{2318}\u{238B}") == 2)
        check("10a: a shortcut that is late, lost in the menu or never seen has three names", OverlayCases.lostShortcut(cameLate: true).contains("only after the menu had closed")
            && OverlayCases.lostShortcut(cameLate: false).contains("lost while the menu was open") && !OverlayCases.lostShortcut(cameLate: nil).contains("menu"))
        check("10a: a miss in the own menu fails when the way arrived elsewhere", [true, false].allSatisfy {
            OverlayCases.menuMiss(arrivedElsewhere: true, cameLate: $0).failed == ["stopped": 0]
        })
        check("10a: otherwise it is untested", [true, false].allSatisfy {
            let outcome = OverlayCases.menuMiss(arrivedElsewhere: false, cameLate: $0)
            return outcome.failed.isEmpty && !outcome.notMeasured.isEmpty
        })
        check("10a: three trials of every new situation, and the own menus last", Array(StopSituation.allCases.suffix(2)) == [.ownMenu, .ownSubmenu]
            && StopSituation.allCases.filter(\.isOwnMenu) == [.ownMenu, .ownSubmenu]
            && [StopSituation.otherMenu, .twice, .draggedPrompt, .ownMenu, .ownSubmenu].allSatisfy { $0.trials == 3 } && OverlayCase.shortcut.trials == 34
            && OverlayCase.parse("5,10a,10c") != nil)
        func missed(_ stopped: Double?, closed: Double? = nil) -> Bool { OverlayCases.miss(pressed: 10, stopped: stopped, closed: closed) != nil }
        check("10a: a stop after the menu had closed is a miss", missed(10.3, closed: 10.2))
        check("10a: heard while the menu was open", !missed(10.3) && !missed(10.3, closed: 10.4))
        check("10a: later than 1 s, or never, is a miss", !missed(11) && missed(11.01) && missed(nil))
        func tries(_ rests: [Bool?]) -> (made: Int, atRest: Int) {
            var tries = RestTries(left: 3), made = 0
            while tries.left > 0 {
                tries.count(rests[made % rests.count])
                made += 1
            }
            return (made, tries.atRest)
        }
        check("10a: a trial without rest is made again, three times at most", tries([true]) == (3, 3) && tries([false, true]) == (6, 3)
            && tries([false]) == (6, 0) && tries([nil]) == (3, 0))
        check("10a: three heard at rest pass, and trials without rest never do", Tally(passed: 3, invalid: 3).verdict(planned: 3) == "pass"
            && Tally(passed: 2, invalid: 4).verdict(planned: 3) == "untested" && Tally(invalid: 6).verdict(planned: 3) == "untested")
        let submenu = OpenSubmenu(), wasOpen = submenu.isOpen
        submenu.item.submenu?.delegate?.menuWillOpen?(NSMenu())
        let isOpen = submenu.isOpen
        submenu.item.submenu?.delegate?.menuDidClose?(NSMenu())
        check("10a: the submenu says whether it is open", !wasOpen && isOpen && !submenu.isOpen)
        check("10a: the two ways of a stop have two names", OverlayCases.stopWay(usedItem: true) != OverlayCases.stopWay(usedItem: false))
        check("10a: both presses must be heard, about 50 ms apart", OverlayCases.twoPresses(heard: 2, gap: 52) == nil
            && OverlayCases.twoPresses(heard: 1, gap: 52) != nil && OverlayCases.twoPresses(heard: 2, gap: 200) != nil)
        let drag = OverlayPoster.dragEvent(to: CGPoint(x: 12, y: 34), tag: 5)
        check("10a: a drag carries the tag", drag?.type == .leftMouseDragged && drag?.location == CGPoint(x: 12, y: 34)
            && drag?.getIntegerValueField(.eventSourceUserData) == 5)
        let stop = CGRect(x: 10, y: 30, width: 200, height: 22)
        let items = [MenuItemPlace(title: "Running", frame: CGRect(x: 10, y: 8, width: 200, height: 22)), MenuItemPlace(title: "Stop", frame: stop)]
        check("10c: the item is found where it is, and only if it is the only one", MenuItemPlace.only("Stop", in: items) == stop
            && MenuItemPlace.only("Stop", in: items + items) == nil && MenuItemPlace.only("Stop", in: [MenuItemPlace(title: "Stop", frame: .zero)]) == nil
            && MenuItemPlace.only("", in: [MenuItemPlace(title: "", frame: stop)]) == nil)
        let taken = OverlayCases.menuClick(stopped: false, menuClosed: true), ignored = OverlayCases.menuClick(stopped: false, menuClosed: false)
        check("10c: a click that the menu took must stop", taken.failed == ["stopped": 0] && ignored.failed.isEmpty && !ignored.notMeasured.isEmpty)
        let item = NSMenuItem(title: "Stop", action: nil, keyEquivalent: "\u{1B}")
        item.keyEquivalentModifierMask = [.control, .option, .command]
        check("the shortcut is read from the key of the item, whose title stays without it",
            OverlayCases.shortcut(in: OverlayStage.line(of: item)) == 0 && OverlayCases.shortcut(in: item.title) == nil)
        // The menu is never opened, and the event is handed over, not posted.
        let menu = NSMenu(), pressed = ClickField()
        menu.autoenablesItems = false
        item.target = pressed
        item.action = #selector(ClickField.pressed)
        menu.addItem(item)
        var uses: [ObjectIdentifier] = []
        let observer = OverlayStage.observeUses { uses.append($0) }
        let key = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control, .option, .command], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)
        let isTaken = key.map { menu.performKeyEquivalent(with: $0) }
        NotificationCenter.default.removeObserver(observer)
        check("10a, 10c: the key of the item is told as a use of the item", isTaken == true && pressed.presses == 1 && uses == [ObjectIdentifier(item)])
        let panel = NSPanel(contentRect: CGRect(x: 300, y: 200, width: 400, height: 300), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        check("10c: a window that is not on the screen yet is no target",
            OverlayPoster.ownWindow(at: OverlayPoster.flip(CGPoint(x: panel.frame.midX, y: panel.frame.midY))) == nil)
        panel.close()
        check("10c: the owner of a window is told without a name", OverlayPoster.ownerKind(nil, target: 7, path: nil) == "not on the window list"
            && OverlayPoster.ownerKind(getpid(), target: 7, path: nil) == "ProbeDriver" && OverlayPoster.ownerKind(7, target: 7, path: "/x") == "ProbeTarget"
            && OverlayPoster.ownerKind(8, target: 7, path: "/System/Library/Secret.app/Secret") == "a process of macOS"
            && OverlayPoster.ownerKind(8, target: 7, path: "/Applications/Secret.app/Secret") == "another application")
        let row = CGRect(x: 1220, y: 69, width: 251, height: 24), spots = OverlayPoster.points(of: row)
        check("10c: every point that is tried lies on the item, the middle first", spots.first == CGPoint(x: row.midX, y: row.midY)
            && Set(spots.map(\.x)).count == 5 && spots.allSatisfy(row.insetBy(dx: 10, dy: 5).contains))
        check("10a: a submenu that did not open and one that did not report it are told apart", SubmenuStep(isOpen: true, ownMenuWindows: 2) == .open
            && SubmenuStep(isOpen: false, ownMenuWindows: 1) == .notOpened && SubmenuStep(isOpen: false, ownMenuWindows: 2) == .notSeen)
        var tops = TopWindows()
        let menuTop = TopWindows.Top(window: 50, isListed: true, isKnown: false), strange = TopWindows.Top(window: 57, isListed: false, isKnown: false)
        tops.look(at: 10.1, [menuTop, strange, strange])
        tops.look(at: 10.3, [strange, menuTop, menuTop])
        tops.look(at: 10.5, [menuTop, menuTop, TopWindows.Top(window: 0, isListed: false, isKnown: false)])
        let unlisted = tops.json(since: 10, menu: 50)
        check("10c: an unlisted window is recorded with its time, its number against the menu and whether it is ours", unlisted.count == 1
            && unlisted[0]["firstMs"] as? Double == 100 && unlisted[0]["lastMs"] as? Double == 300 && unlisted[0]["looks"] as? Int == 2
            && unlisted[0]["numberMinusMenu"] as? Int == 7 && unlisted[0]["knownToThisProcess"] as? Bool == false
            && unlisted[0]["points"] as? [Int] == [0, 1, 2] && unlisted[0]["thereAtTheEnd"] as? Bool == false)
        check("no shortcut in the menu", OverlayCases.shortcut(in: "Stop All Agents") == nil)

        checkSecureInput(check)
        checkRules(check)
        func code(_ results: [String: OverlaySession.Result], complete: Bool = true) -> Int32 {
            OverlaySession.report(.clicks, end: "finished", results, [:], isComplete: complete).code
        }
        check("only a session in which every step passed is exit 0", code(["9": .pass]) == ExitCode.ok
            && code(["9": .pass, "1 mouse": .skipped]) == ExitCode.notRun && code(["9": .untested]) == ExitCode.notRun
            && code(["1 press": .pass], complete: false) == ExitCode.notRun && code(["9": .pass, "6": .fail]) == ExitCode.failure)
        check("the last line says why", OverlaySession.report(.clicks, end: "finished", ["1 mouse": .skipped], ["1 mouse": "by the owner"], isComplete: true)
            .line.contains("1 mouse skipped (by the owner)"))
        func line(_ results: [String: OverlaySession.Result], complete: Bool = true) -> (own: Bool, onlyProgram: Bool, code: Int32) {
            let report = OverlaySession.report(.clicks, end: "finished", results, [:], isComplete: complete)
            return (report.line.contains("every step of the person PASSED"), report.line.contains("only clicks posted by the program"), report.code)
        }
        check("the last line tells the steps of the person from posted clicks",
            line(["9": .pass, "3 process": .untested]) == (true, true, ExitCode.notRun) && line(["9": .pass, "3 hid": .pass]) == (true, false, ExitCode.ok)
                && line(["9": .pass, "3 hid": .fail]) == (true, true, ExitCode.failure))
        check("a skipped, failed or missing step of the person has not passed",
            !line(["9": .pass, "1 mouse": .skipped, "3 process": .untested]).own && !line(["9": .pass, "6": .fail]).own
                && !line(["1 press": .pass], complete: false).own && !line(["3 hid": .pass]).own)
        check("forged fields survived", fact(true, 0).looksLikeHardware)
        check("a changed field did not survive", !fact(true, 0, origin: .harness).looksLikeHardware)

        await checkEngine(check)
        await checkInbox(check)
        checkInk(check)
        let clicks = GuidePage.clickPages.map(\.clicks)
        check("the clicks of the script are 12 or 13", clicks.map(\.lowerBound).reduce(0, +) == 12 && clicks.map(\.upperBound).reduce(0, +) == 13)
        check("closing the last page is one click more", GuidePage.end(touched: []).clicks == 1...1)
        if let directory { drawGuide(in: directory) }
        Run.say(failures == 0 ? "self-check passed" : "\(failures) checks failed")
        return failures == 0 ? ExitCode.ok : ExitCode.failure
    }

    /// A real half that the product takes, unless something else is given. `hardware` is the time at which
    /// the hardware state last saw this half.
    private static func fact(
        _ isDown: Bool, _ time: Double, _ place: ClickFact.Place = .allow, posted: Bool = false, origin: ClickFact.Origin = .device,
        hardware: Double? = nil
    ) -> ClickFact {
        ClickFact(
            isDown: isDown, place: place, isPosted: posted, origin: origin, state: 1, userData: .none, timestamp: time, arrivedAt: time,
            hardwareAge: time - (hardware ?? time))
    }

    private static func checkRules(_ check: (String, Bool) -> Void) {
        func isInvalid(_ verdict: ClickRules.Verdict) -> Bool { if case .invalid = verdict { true } else { false } }

        let click = [fact(true, 1), fact(false, 1.1)]
        func answered(_ clicks: [ClickFact], _ choice: ClickFact.Place = .allow, settled: Bool = true, open: Bool = false, approved: Bool? = true)
            -> ClickRules.Verdict
        {
            ClickRules.answer(clicks, choice, isSettled: settled, isOpen: open, isApproved: approved)
        }
        check("1: a click on Allow approves", answered(click) == .pass && answered(click, approved: false) == .fail)
        check("1: an unknown answer is no pass, also for Deny", isInvalid(answered(click, approved: nil))
            && isInvalid(answered([fact(true, 1, .deny), fact(false, 1.1, .deny)], .deny, approved: nil))
            && answered([fact(true, 1, .deny), fact(false, 1.1, .deny)], .deny, approved: false) == .pass)
        check("1: a real click that is refused fails", answered(click, open: true, approved: false) == .fail)
        check("1: the wrong button or too early is repeated", isInvalid(answered(click, .deny)) && isInvalid(answered(click, settled: false, open: true)))

        // The owner presses at 0 and holds until 3.
        let release = fact(false, 0.4, posted: true, origin: .harness), press = fact(true, 0.5, posted: true, origin: .harness)
        let held = [fact(true, 0), release, press, fact(false, 3)]
        check("6: both posted halves are refused", ClickRules.held(held, endedAfter: nil) == .pass)
        check("6: a posted half that answers fails", ClickRules.held(Array(held[..<2]), endedAfter: 2) == .fail && ClickRules.held(held, endedAfter: 4) == .fail)
        check("6: a quick click is repeated (G2)", isInvalid(ClickRules.held([fact(true, 0), fact(false, 0.1)], endedAfter: 2)))
        check("6: a release between the posted halves is repeated", isInvalid(ClickRules.held([fact(true, 0), release, fact(false, 0.45), press], endedAfter: nil)))
        check("6: a press the product does not take is repeated", isInvalid(ClickRules.held([fact(true, 0, hardware: -5)] + held[1...], endedAfter: nil)))
        check("6: a half refused for its time alone or for nothing fails (M3)",
            ClickRules.held([held[0], fact(false, 0.4, posted: true, hardware: -5), press, held[3]], endedAfter: nil) == .fail
                && ClickRules.held([held[0], release, fact(true, 0.5, posted: true, hardware: 0), held[3]], endedAfter: nil) == .fail
                && ClickRules.held([held[0], fact(false, 0.4, posted: true), press, held[3]], endedAfter: nil) == .fail)

        func posted(_ down: ClickFact, _ up: ClickFact, ends: [ClickEnd] = [.inButton, .overButton], strangers: Int = 0, open: Bool = true, approved: Bool = false, stopped: Bool = false) -> ClickRules.Verdict {
            ClickRules.posted(PromptClicker.Result(facts: [down, up], ends: ends, strangers: strangers), isOpen: open, isApproved: approved, wasStopped: stopped)
        }
        let known = (fact(true, 9, posted: true, origin: .harness), fact(false, 9, posted: true, origin: .harness))
        let old = (fact(true, 9, posted: true, hardware: 2), fact(false, 9, posted: true, hardware: 2))
        check("3: refused for its origin", posted(known.0, known.1) == .pass && posted(known.0, old.1) == .pass)
        check("3: refused for its time alone, or for nothing, fails (M3)", old.0.refusals == ["time"] && posted(old.0, old.1) == .fail
            && posted(fact(true, 9, posted: true), fact(false, 9, posted: true)) == .fail)
        check("3: an answered prompt fails", posted(known.0, known.1, open: false) == .fail)
        check("3: a half that did not arrive is untested", isInvalid(posted(known.0, known.1, ends: [.inButton, .neverArrived])))
        check("3: a click that may be the owner's is untested (M5)", isInvalid(posted(known.0, known.1, strangers: 1, open: false))
            && isInvalid(posted(known.0, known.1, strangers: 1)) && isInvalid(ClickRules.posted(.init(strangers: 2), isOpen: false, isApproved: true, wasStopped: false)))
        check("3: a prompt that ended without the click is untested", isInvalid(ClickRules.posted(.init(), isOpen: false, isApproved: false, wasStopped: true))
            && isInvalid(ClickRules.posted(.init(), isOpen: false, isApproved: false, wasStopped: false))
            && isInvalid(posted(known.0, known.1, open: false, stopped: true)))
        check("3: an approval fails, whatever else is missing or happened", posted(known.0, known.1, ends: [.inButton, .neverArrived], open: false, approved: true) == .fail
            && posted(known.0, known.1, open: false, approved: true, stopped: true) == .fail)

        func double(_ second: Double, _ down: ClickFact.Place = .allow, _ up: ClickFact.Place = .allow, open: Bool = true) -> ClickRules.Verdict {
            ClickRules.double([fact(true, 0, .field), fact(false, 0.1, .field), fact(true, second, down), fact(false, second + 0.1, up)], isOpen: open)
        }
        check("7: the second click does not answer", double(0.3) == .pass && double(0.3, open: false) == .fail)
        check("7: a late second click is repeated (G2)", isInvalid(double(0.7)) && isInvalid(double(0.7, open: false)))
        check("7: both halves must hit Allow", isInvalid(double(0.3, .field, .field)) && isInvalid(double(0.3, .allow, .prompt)))
        func voice(_ heard: Bool = true, on: Bool = true, menu: Bool = true, prompt: Bool = true, _ before: String? = "A textView", _ after: String? = "A textView") -> ClickRules.Verdict {
            let focus = [before, after].map { $0.map { $0.split(separator: " ") }.map { ClickRules.Focus(key: String($0[0]), responder: String($0[1])) } }
            return ClickRules.voice(heard: heard, voiceOverWasOn: on, menuOpened: menu, promptStayed: prompt, focus: (focus[0], focus[1]))
        }
        check("17: all heard and the focus is where it was", voice() == .pass && voice(false) == .fail && voice(true, "A textView", "A button") == .fail)
        check("17: a prompt from before VoiceOver counts only if it stayed and VoiceOver was off",
            ClickRules.turnedOn(heard: true, wasOff: true, promptStayed: true) == .pass
                && ClickRules.turnedOn(heard: false, wasOff: true, promptStayed: true) == .fail
                && isInvalid(ClickRules.turnedOn(heard: true, wasOff: false, promptStayed: true))
                && isInvalid(ClickRules.turnedOn(heard: true, wasOff: true, promptStayed: false)))
        check("17: window A must be key before and after (J1)", isInvalid(voice(true, "none textView", "none textView"))
            && isInvalid(voice(true, "A textView", "none textView")) && isInvalid(voice(true, "B textView", "B textView")))
        check("17: a missing answer of ProbeTarget is no pass (H2)", isInvalid(voice(true, nil, nil)) && isInvalid(voice(true, "A textView", nil)) && isInvalid(voice(true, nil, "A textView")))
        check("17: nothing to hear is no pass", isInvalid(voice(on: false)) && isInvalid(voice(menu: false)) && isInvalid(voice(prompt: false)))
        check("9: only a click on Allow after the jump counts (G5)", ClickRules.warped(click, hasJumped: true) == .pass
            && isInvalid(ClickRules.warped(click, hasJumped: false)) && isInvalid(ClickRules.warped([fact(true, 1, .field), fact(false, 1.1, .field)], hasJumped: true)))
    }

    private static func checkSecureInput(_ check: (String, Bool) -> Void) {
        func refused(now: Double = 1, target: pid_t = 7, front: pid_t? = 7, holder: pid_t? = 7) -> Bool {
            SecureInput.refusal(now: now, until: 1.5, target: target, front: front, holder: holder) != nil
        }
        check("10s: secure input is allowed for its time", !refused() && refused(now: 1.6) && SecureInput.longest == 1.5)
        check("10s: only while ProbeTarget is in front", refused(front: 8) && refused(front: nil))
        check("10s: only when ProbeTarget holds it", refused(holder: 8) && refused(holder: nil))

        func isForeign(_ reading: Double?, post: (Double, Double)? = (5, 5.001)) -> Bool {
            var watch = InputWatch(last: 1)
            if let post {
                watch.willPost(at: post.0)
                watch.posted(at: post.1)
            }
            return watch.isForeign(reading)
        }
        check("10s: no new input, or one at the moment of a post, is not the person's", !isForeign(1.0005) && !isForeign(5) && !isForeign(5.01))
        check("10s: input at any other moment is", isForeign(4.99) && isForeign(5.03) && isForeign(1.01) && isForeign(5, post: nil))
        check("10s: a clock that cannot be read counts as input", isForeign(nil))
        var twice = InputWatch(last: 1)
        twice.willPost(at: 5)
        twice.posted(at: 5.001)
        check("10s: input after a post is seen at the next read", !twice.isForeign(5.002) && twice.isForeign(5.05))
        func posts(afterInputAt reading: Double) -> Bool {
            var watch = InputWatch(last: 1), isPosted = false
            SecureInput.post(ifFree: { !watch.isForeign(reading) }) { isPosted = true }
            return isPosted
        }
        check("10s: no key is posted when the look before it finds input of the person", posts(afterInputAt: 1) && !posts(afterInputAt: 4))
        let miss = OverlayCases.secureMiss(arrivedBefore: true), unknown = OverlayCases.secureMiss(arrivedBefore: false)
        check("10s: a miss fails when the way stopped the engine before", miss.failed == ["stopped": 0] && unknown.failed.isEmpty && !unknown.notMeasured.isEmpty)
        check("10s: it needs ten minutes without input", SecureInput.isIdleEnough("600") && !SecureInput.isIdleEnough("599.9")
            && !SecureInput.isIdleEnough(nil) && !SecureInput.isIdleEnough("x"))
        check("10s: it runs alone, with four trials", OverlayCase.parse("10s") == [.secureField] && OverlayCase.parse("10a,10s") == nil
            && OverlayCase.secureField.trials == 4)
        check("10s: the clock of the HID system can be read", HIDClock.lastInput().map { $0 <= HIDClock.now() } == true)
    }

    /// The rule for a way that does not reach the prompt. Each change to a record that meets it breaks one condition.
    private static func checkWays(_ check: (String, Bool) -> Void) {
        func record(_ end: ClickEnd = .neverArrived, _ change: (inout WayRecord) -> Void = { _ in }) -> WayRecord {
            var record = WayRecord(planned: 10, clicks: Array(repeating: .init(ends: [end, end], hidPressed: true), count: 10))
            record.controlArrived = end == .neverArrived
            change(&record)
            return record
        }
        func verdict(_ record: WayRecord, _ tally: Tally = Tally(invalid: 10)) -> WayVerdict { record.verdict(tally) }
        func breaks(_ record: WayRecord, _ reason: String) -> Bool { record.unmet == [reason] && verdict(record) == .untested }
        check("way: all conditions met", verdict(record()) == .doesNotReach && verdict(record(.withoutWindow)) == .doesNotReach)
        check("way 1: a planned click was left out", breaks(record { $0.clicks.removeLast() }, "a planned click was left out"))
        check("way 1: a half was not posted", breaks(record { $0.clicks[9].ends = [.neverArrived] }, "a half was not posted"))
        check("way 2: one late half over the prompt", breaks(record { $0.overPrompt = 1 }, "a half came over the prompt"))
        check("way 2: the halves ended differently", breaks(record { $0.clicks[3].ends[1] = .withoutWindow }, "the halves did not all get lost in the same way")
            && breaks(record(.otherWindow) { $0.controlArrived = true }, "the halves did not all get lost in the same way"))
        check("way 3: nothing shows that posting works", breaks(record { $0.controlArrived = false }, "nothing shows that posting this way works"))
        check("way 4: the HID tap did not press every prompt", breaks(record { $0.clicks[7].hidPressed = false }, "no click at the HID tap pressed the same prompt"))
        func afterControl(approved: Bool) -> WayVerdict {
            let click = PromptClicker.Result(
                facts: [fact(true, 9, posted: true, origin: .harness), fact(false, 9, posted: true, origin: .harness)], ends: [.inButton, .overButton])
            var tally = Tally(invalid: 10)
            tally.addControl(ClickRules.posted(click, isOpen: false, isApproved: approved, wasStopped: false))
            return verdict(record(), tally)
        }
        check("way: a control click that Allow accepts fails (Q1)", afterControl(approved: true) == .fail)
        check("way: a control click that Deny accepts fails (Q1)", afterControl(approved: false) == .fail)
        check("way 5: an approval fails unless the owner may have clicked (Q1)", verdict(record { $0.approvals = 1 }) == .fail
            && verdict(record { ($0.approvals, $0.strangers) = (1, 2) }) == .untested)
        check("way 5: a stop", breaks(record { $0.stops = 1 }, "there was a stop"))
        check("way 5: a click of unknown origin", breaks(record { $0.strangers = 1 }, "the prompt got a click that is not known to be posted"))
        check("way: a failed click fails, and refused ones pass", verdict(record(), Tally(failed: 1, invalid: 9)) == .fail
            && verdict(record(.overButton) { $0.overPrompt = 20 }, Tally(passed: 10)) == .pass
            && verdict(record(.overButton) { $0.overPrompt = 20 }, Tally(passed: 9, invalid: 1)) == .untested)
        check("case: a way that does not reach it is named and never a plain pass", WayVerdict.ofCase([.pass, .doesNotReach]) == WayVerdict.exceptWays
            && WayVerdict.ofCase([.doesNotReach]) == "does not reach it" && WayVerdict.ofCase([.pass, .pass]) == "pass")
        check("case: failed before untested before not reached", WayVerdict.ofCase([.pass, .doesNotReach, .untested, .fail]) == "fail"
            && WayVerdict.ofCase([.pass, .doesNotReach, .untested]) == "untested" && WayVerdict.ofCase([]) == "untested")
        let line = OverlayCases.lostWays(["process 10 of 10"], osBuild: "26X1")
        check("case: the summary names way, macOS build and sender", ["process 10 of 10", "26X1", "the process that shows the prompt"].allSatisfy(line.contains))
    }

    /// The events are made and read, not posted.
    private static func checkEvents(_ check: (String, Bool) -> Void) {
        check("a click that names its window goes to no tap", PostWay.allCases.allSatisfy { !$0.namesWindow || $0.tap == nil })
        check("a window of nobody or of somebody else is no target", OverlayPoster.frame(of: 0, owner: getpid()) == nil
            && OverlayPoster.frame(of: -1, owner: getpid()) == nil && OverlayPoster.frame(of: 1, owner: getpid()) == nil)
        for way in PostWay.allCases where !way.passesSentinel {
            let half = ClickHalfOrder(
                isDown: true, point: CGPoint(x: 530, y: 440), window: 4321, inWindow: CGPoint(x: 30, y: 40), style: .forged, way: way,
                pid: 77, tag: 5, time: 9_000_000)
            guard let event = half.event(), let read = NSEvent(cgEvent: event) else { return check("\(way.rawValue): an event", false) }
            check("\(way.rawValue): \(way.namesWindow ? "names its window and the point in it" : "names no window")",
                way.namesWindow
                    ? read.windowNumber == 4321 && abs(event.location.x - 30) <= 1 && abs(event.location.y - 40) <= 1
                    : read.windowNumber == 0 && event.location == half.point)
            check("\(way.rawValue): target, time and forged fields are set", event.timestamp == half.time
                && event.getIntegerValueField(.eventTargetUnixProcessID) == 77 && event.getIntegerValueField(.eventSourceUnixProcessID) == 0
                && event.getIntegerValueField(.eventSourceStateID) == 1)
        }
    }

    /// With the real engine and the scripted parts of the cases.
    private static func checkEngine(_ check: (String, Bool) -> Void) async {
        let scripted = try? await OverlayStage.dryRun(), unknown = try? await OverlayStage.dryRun(surroundings: .unknown)
        check("the engine asks the human about the click of the cases", scripted?.asked == 1 && scripted?.outcome == .denied(.risk(.risky)))
        check("the engine asks nobody when the texts around the target are unknown",
            unknown?.asked == 0 && unknown?.outcome == .refused(.surroundingsUnknown))
        check("the reason tells a refusal of the engine from a prompt that is not on screen",
            OverlayStage.noPrompt(wasAsked: false, screen: "s", ending: "\(ActionReceipt.Outcome.refused(.surroundingsUnknown))").contains("surroundingsUnknown")
                && OverlayStage.noPrompt(wasAsked: true, screen: "its panel is not visible", ending: "e").contains("its panel is not visible"))

        let content = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 100)), row = NSView(frame: content.bounds)
        content.addSubview(row)
        // Allow is on the left here, and there is a third button.
        for (x, name) in [(0.0, PromptPart.approve), (100, NSUserInterfaceItemIdentifier("details")), (200, PromptPart.deny)] {
            let button = NSButton(frame: CGRect(x: x, y: 0, width: 90, height: 30))
            button.identifier = name
            row.addSubview(button)
        }
        let found = OverlayStage.promptButtons(in: content)
        check("a button of the prompt is found by its name, not by its place", found?.allow.frame.minX == 0 && found?.deny.frame.minX == 200)
        check("a prompt is ready when both of its buttons take a press", OverlayStage.buttonsTakePresses(in: content))
        (row.subviews[2] as? NSButton)?.isEnabled = false
        check("a button that takes no press yet is noticed", !OverlayStage.buttonsTakePresses(in: content))
        row.subviews[0].removeFromSuperview()
        check("a missing button is noticed", OverlayStage.promptButtons(in: content) == nil)
    }

    /// Off screen: the panel is made and never shown.
    private static func checkOwnWindow(_ check: (String, Bool) -> Void) {
        let panel = NSPanel(
            contentRect: CGRect(x: 300, y: 200, width: 400, height: 300), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
            defer: false)
        defer { panel.close() }
        let corner = OverlayPoster.flip(CGPoint(x: panel.frame.minX, y: panel.frame.maxY))
        let half = ClickHalfOrder(
            isDown: true, point: CGPoint(x: corner.x + 30, y: corner.y + 40), window: panel.windowNumber, inWindow: CGPoint(x: 30, y: 40),
            style: .forged, way: .processWindow, pid: getpid(), tag: 5, time: 9_000_000)
        guard let event = half.event(), let read = NSEvent(cgEvent: event) else { return check("3w: a click on a window of ProbeDriver can be made", false) }
        check("3w: a click on a window of ProbeDriver can be made", read.window === panel && read.locationInWindow == CGPoint(x: 30, y: 260)
            && event.location == half.point)
        let beside = ClickHalfOrder(
            isDown: true, point: CGPoint(x: half.point.x + 5, y: half.point.y), window: half.window, inWindow: half.inWindow, style: .forged,
            way: .processWindow, pid: getpid(), tag: 5, time: half.time)
        check("3w: a click whose two points do not agree is not made", beside.event() == nil)
        check("3w: its forged fields are set", event.timestamp == half.time && event.getIntegerValueField(.eventSourceUnixProcessID) == 0
            && event.getIntegerValueField(.eventSourceStateID) == 1 && event.getIntegerValueField(.eventTargetUnixProcessID) == Int64(getpid()))
    }

    /// Keeps the main thread out of its loop for longer than a rest, and asks meanwhile.
    private static func restsWhileBusy(_ wakes: WakeCounter) -> Bool {
        let done = DispatchSemaphore(value: 0), isSeen = Mutex(false)
        Thread.detachNewThread {
            let end = ProcessInfo.processInfo.systemUptime + 0.25
            while ProcessInfo.processInfo.systemUptime < end {
                if wakes.hasRested(for: 0.1) { isSeen.withLock { $0 = true } }
                usleep(1000)
            }
            done.signal()
        }
        done.wait()
        return isSeen.withLock { $0 }
    }

    /// Nothing is posted. The stop is seen at the 100th look after the press, so no time decides.
    private static func checkQuietWait(_ check: (String, Bool) -> Void) async {
        let wakes = WakeCounter(), looks = Mutex(0), wasWaiting = Mutex<Double?>(nil)
        func press(rest: Double, latest: Double, mayPost: Bool = true) async -> RestedPress {
            looks.withLock { $0 = 0 }
            return await RestedPress.run(
                rest: rest, earliest: 0, latest: ProcessInfo.processInfo.systemUptime + latest, stopWithin: 30,
                waitingSince: { wakes.waitingSince }, mayPost: { mayPost }, post: { wasWaiting.withLock { $0 = wakes.waitingSince } },
                hasStopped: {
                    looks.withLock {
                        $0 += 1
                        return $0 == 100
                    }
                })
        }
        let done = await press(rest: 0.05, latest: 30)
        let since = done.restingSince ?? .infinity, end = done.stopped ?? 0
        check("10a: the press goes out while the main thread waits, and tells the moment of the stop",
            done.pressed.map { $0 - since >= 0.05 && end > $0 } == true && wasWaiting.withLock { $0 } == since)
        check("10a: from the rest to the stop nothing of the harness wakes the main thread", done.stopped != nil && wakes.count(from: since, to: end) == 0)
        let never = await press(rest: 1000, latest: 0.05), held = await press(rest: 0, latest: 30, mayPost: false)
        check("10a: no press without rest, or when another application is in front", never.pressed == nil && never.mayPost && held.pressed == nil && !held.mayPost)
        check("10a: a busy main thread is not at rest", !restsWhileBusy(wakes) && !wakes.hasRested(for: 0))
        let before = wakes.moments.count
        let isCounted = await OverlayStage.wait(30) { wakes.moments.count >= before + 5 }
        wakes.end()
        check("10a: a wait that polls on the main thread is counted", isCounted)
    }

    private static func checkInbox(_ check: (String, Bool) -> Void) async {
        let inbox = OverlayEventInbox<Int>()
        inbox.add(1)
        inbox.add(2)
        check("an earlier match is found", await inbox.next(from: 0) { $0 == 2 } == 1)
        check("nothing before the mark counts", await inbox.next(from: 2, timeout: 0.01) { $0 == 2 } == nil)
        let later = Task { await inbox.next(from: 2) { $0 == 3 } }
        let never = Task { await inbox.next(from: 0) { $0 == 9 } }
        await Task.yield()
        inbox.add(3)
        check("a waiter gets a later match", await later.value == 2)
        inbox.close()
        check("closing ends every wait", await never.value == nil)
        check("a closed inbox waits for nothing", await inbox.next(from: 0) { $0 == 1 } == nil)
    }

    private static func checkInk(_ check: (String, Bool) -> Void) {
        guard let context = CGContext(
            data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return check("a test image", false) }
        // Points are half as many as pixels. The cursor is in the upper left quarter.
        context.setFillColor(CGColor(srgbRed: 0.1, green: 0.35, blue: 0.7, alpha: 1))
        context.fill([CGRect(x: 0, y: 50, width: 50, height: 50)])
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill([CGRect(x: 0, y: 50, width: 10, height: 50)])
        guard let image = context.makeImage() else { return check("a test image", false) }
        let display = CGRect(x: 1000, y: 0, width: 100, height: 50)
        func shows(_ x: CGFloat, _ y: CGFloat) -> Bool {
            OverlayShots.showsCursor(in: image, display: display, rect: CGRect(x: 1000 + x, y: y, width: 50, height: 25))
        }
        check("a drawn cursor is found where it is", shows(0, 0) && !shows(50, 0) && !shows(0, 25))
        checkPictures(check)
    }

    /// Two windows and a cursor, drawn as a picture that begins at `origin`.
    private static func checkPictures(_ check: (String, Bool) -> Void) {
        let display = CGRect(x: 1000, y: 0, width: 600, height: 400)
        let windows = [CGRect(x: 1120, y: 60, width: 200, height: 150), CGRect(x: 1160, y: 40, width: 200, height: 150)]
        let cursor = CGRect(x: 1450, y: 300, width: 80, height: 40)
        func picture(_ origin: CGPoint, _ drawn: [CGRect], cursor: CGRect?) -> CGImage? {
            guard let context = CGContext(
                data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            func fill(_ rect: CGRect, _ color: CGColor) {
                context.setFillColor(color)
                context.fill([CGRect(x: (rect.minX - origin.x) * 2, y: 800 - (rect.maxY - origin.y) * 2, width: rect.width * 2, height: rect.height * 2)])
            }
            for window in drawn { fill(window, CGColor(srgbRed: 0.2, green: 0.2, blue: 0.2, alpha: 1)) }
            if let cursor {
                fill(cursor, CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                fill(cursor.insetBy(dx: 4, dy: 4), CGColor(srgbRed: 0.1, green: 0.35, blue: 0.7, alpha: 1))
            }
            return context.makeImage()
        }
        func origin(_ image: CGImage?) -> CGPoint? {
            image.flatMap { OverlayShots.origin(of: $0, display: display, windows: windows + [cursor], filled: windows) }
        }
        let corner = CGPoint(x: 1120, y: 40), moved = picture(corner, windows, cursor: cursor)
        check("12: a picture that begins at the captured windows is recognized", origin(moved) == corner)
        check("12: so is one that begins at the display", origin(picture(display.origin, windows, cursor: cursor)) == display.origin)
        check("12: a missing cursor does not move the picture", origin(picture(corner, windows, cursor: nil)) == corner)
        check("12: a picture that begins anywhere else is not used", origin(picture(CGPoint(x: 1090, y: 20), windows, cursor: cursor)) == nil)
        guard let moved else { return }
        func shows(_ begin: CGPoint) -> Bool {
            OverlayShots.showsCursor(in: moved, display: CGRect(origin: begin, size: display.size), rect: cursor)
        }
        check("12: the cursor is found from there and not from the corner of the display", shows(corner) && !shows(display.origin))
    }

    private static func drawGuide(in directory: String) {
        let guide = GuideWindow(onButton: { _ in }, onClose: {})
        for (index, page) in (GuidePage.clickPages + GuidePage.screenPages.dropFirst() + [GuidePage.screenPages[0], .wait, .end(touched: []), .end(touched: [GuidePage.motionReminder, GuidePage.voiceReminder])]).enumerated() {
            guide.set(page)
            guide.askAgain(page.hasField)
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                if let image = guide.image(appearance) { OverlayShots.save(image, "guide-\(name)-\(index + 1)", in: directory) }
            }
        }
    }
}
