import ApplicationServices
import CoreGraphics
import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Testing
@testable import AXDriver
@testable import SystemKit

private func click(_ ref: ElementRef, expect: Condition? = nil) -> Intent { .click(.element(ref), expect: expect) }
private func type(_ text: String, _ ref: ElementRef) -> Intent { .typeText(text, into: .element(ref)) }

@Suite struct ActionTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    private func offer(_ intent: Intent, _ proximity: Proximity = .sameApp) -> Offer? {
        harness.driver.offer(intent, context: OfferContext(seat: Harness.seat, window: FakeApp.leased, proximity: proximity))
    }

    /// Pressing button 10 writes "on" into text 20 beside it.
    private func addLamp() {
        app.add(8, "AXGroup")
        app.addButton(10, "Light", to: 8)
        app.add(20, "AXStaticText", value: .text("off"), to: 8)
        app.change { $0.onPress = { _, state in state.change(20) { $0.value = .text("on") } } }
    }

    private func addScrollArea(position: Double = 0) {
        app.add(30, "AXScrollArea") { area in
            area.attributes.frame = CGRect(x: 500, y: 30, width: 200, height: 100)
            area.links = [.verticalScrollBar: 32, .horizontalScrollBar: 33]
        }
        app.add(31, "AXTextArea", label: "Page", value: .text("long"), to: 30) {
            $0.attributes.frame = CGRect(x: 500, y: 30, width: 600, height: 1100)
        }
        for bar in Int32(32)...33 {
            app.add(bar, "AXScrollBar", value: .number(position), to: 30) { $0.settable = [.value] }
        }
    }

    // MARK: - Offers

    @Test func offersOnlyWhatNamesAnElement() {
        let element = Target.element(ElementRef(token: "e1"))
        let point = Target.point(WindowPoint(x: 1, y: 1))
        for intent in [Intent.click(element), .typeText("a", into: element), .scroll(element, dx: 0, dy: 1)] {
            #expect(offer(intent) == Offer())
            #expect(offer(intent, .otherApp) == Offer())
            #expect(offer(intent, .sameWindow) == nil)
        }
        for intent in [
            Intent.click(point), .typeText("a", into: point), .typeText("a"), .scroll(point, dx: 0, dy: 1), .hover(element),
            .pressKey(KeyPress(key: "a")), .drag(from: element, to: element, kind: .pointer), .scroll(element, dx: 0, dy: 0),
        ] { #expect(offer(intent) == nil) }
    }

    @Test func offersAMenuButtonOnlyAsADisturbanceAndNeverOpensIt() async throws {
        app.add(10, "AXPopUpButton", label: "Font") { $0.canPress = true }
        let ref = try await harness.ref("Font")
        #expect(offer(click(ref)) == Offer(disturbances: [.keyWindow]))
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.unsupported))
        #expect(app.pressed.isEmpty)
    }

    @Test func offerAnswersWhileAnActionAndAReleaseHang() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        let blocker = app.hang(.press)
        let action = harness.start(click(ref))
        try await blocker.entered()
        let release = Task { try await harness.release() }
        #expect(try await within { offer(click(ref)) } == Offer())
        blocker.open()
        try await release.value
        #expect(try await harness.end(action).isVerified)
    }

    @Test func offerAnswersFromInsideAnAuthorization() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        let asked = Signal()
        harness.validity.during(1) {
            if offer(click(ref)) == Offer() { asked.fire() }
        }
        #expect(try await harness.perform(click(ref)).isVerified)
        try await within { await asked.wait() }
    }

    // MARK: - Press

    @Test func aPressWithAVisibleEffectIsVerified() async throws {
        addLamp()
        let result = try await harness.perform(click(harness.ref("Light")))
        #expect(result.isVerified)
        #expect(result.report == .clean)
        #expect(app.pressed == [10])
        #expect(harness.validity.events == 1)
    }

    @Test func aSuccessThatChangedNothingIsNotVerified() async throws {
        app.addButton(10, "Light")
        #expect(try await harness.perform(click(harness.ref("Light"))).isUnverified)
        #expect(app.pressed == [10])
    }

    @Test func aFailureThatDidSomethingIsNotReportedAsNotDispatched() async throws {
        addLamp()
        app.change { $0.actionError = .cannotComplete }
        #expect(try await harness.perform(click(harness.ref("Light"))).isVerified)
    }

    @Test(arguments: [AXCallFailure.cannotComplete, .invalidElement, AXCallFailure(.actionUnsupported)])
    func noErrorOfTheActionItselfMeansNothingHappened(error: AXCallFailure) async throws {
        app.addButton(10, "Light")
        app.change { $0.actionError = error }
        #expect(try await harness.perform(click(harness.ref("Light"))).isUnverified)
    }

    @Test func aRefusedActionIsNotProvenByAChangeElsewhere() async throws {
        addLamp()
        app.change { $0.actionError = AXCallFailure(.actionUnsupported) }
        #expect(try await harness.perform(click(harness.ref("Light"))).isUnverified)
    }

    @Test func anEffectThatComesLaterIsSeenWhenTheAppReportsIt() async throws {
        app.add(8, "AXGroup")
        app.addButton(10, "Light", to: 8)
        app.add(20, "AXStaticText", value: .text("off"), to: 8)
        let ref = try await harness.ref("Light")
        harness.clock.holdShortSleeps()
        let action = harness.start(click(ref))
        try await harness.clock.waitForSleeper(in: AccessibilityDriver.settleTime)
        app.change { state in state.change(20) { $0.value = .text("on") } }
        app.notify()
        // Ends the pause after the notification, should the first look have missed the change.
        let clock = harness.clock
        let pause = Task { try? await clock.waitForSleeper(in: .milliseconds(50)); clock.advance(by: .milliseconds(50)) }
        #expect(try await harness.end(action).isVerified)
        pause.cancel()
    }

    @Test func aWindowThatChangesAllTheTimeProvesNothing() async throws {
        app.addButton(10, "Light")
        app.add(20, "AXStaticText", value: .number(0))
        app.change { $0.beforeEach[.value] = { $0.tick(20) } }
        #expect(try await harness.perform(click(harness.ref("Light"))).isUnverified)
        #expect(app.pressed == [10])
    }

    /// A text beside the button goes on by itself after a press that did nothing.
    @Test(arguments: [
        ("AXStaticText", .text("5 s ago"), .text("6 s ago")), ("AXStaticText", .text("23 hours ago"), .text("1 day ago")),
        ("AXStaticText", .text("10:30:05"), .text("10:30:06")), ("AXProgressIndicator", .number(0.4), .number(0.5)),
        ("AXStaticText", .text("0:41"), .text("0:42")), ("AXStaticText", .text("0:59"), .text("1:00:00")), ("AXStaticText", .text("9 %"), .text("10 %")),
        ("AXStaticText", .text("41 of 90 MB"), .text("42.5 of 90 MB")), ("AXStaticText", .text("3 unread"), .text("4 unread")),
        ("AXStaticText", .text("1 item"), .text("2 items")), ("AXStaticText", .text("1 new reply"), .text("12 new replies")),
        ("AXStaticText", .text("1 box"), .text("2 boxes")), ("AXStaticText", .text("1 class left"), .text("2 classes left")),
        ("AXStaticText", .text("11:59 AM"), .text("12:00 PM")), ("AXStaticText", .text("11:59 a.m."), .text("12:00 p.m.")),
        ("AXStaticText", .text("오전 11:59"), .text("오후 12:00")),
        ("AXStaticText", .number(3), .number(4)), ("AXSlider", .number(0.4), .number(0.5)),
    ] as [(String, AXContent, AXContent)])
    func whatChangesByItselfProvesNothing(role: String, before: AXContent, after: AXContent) async throws {
        app.add(8, "AXTable")
        app.add(9, "AXRow", to: 8)
        app.add(20, "AXStaticText", value: .text("a.zip"), to: 9)
        app.add(21, role, value: before, to: 9)
        app.addButton(10, "Light", to: 9)
        app.change { $0.onPress = { _, state in state.change(21) { $0.value = after } } }
        #expect(try await harness.perform(click(harness.ref("Light"))).isUnverified)
        #expect(app.pressed == [10])
    }

    /// A number in the value of the target counts, and so does a state beside it or another word.
    @Test(arguments: [
        (true, "AXIncrementor", .number(3), .number(4)), (true, "AXSlider", .text("3 pt"), .text("4 pt")),
        (false, "AXCheckBox", .number(0), .number(1)), (false, "AXStaticText", .text("3 unread"), .text("3 read")),
        (false, "AXStaticText", .text("Files"), .text("File")), (false, "AXStaticText", .text("1 item"), .text("1 folder")),
    ] as [(Bool, String, AXContent, AXContent)])
    func whatDoesNotGoOnByItselfProvesThePress(isTarget: Bool, role: String, before: AXContent, after: AXContent) async throws {
        app.add(8, "AXTable")
        app.add(9, "AXRow", to: 8)
        app.add(20, "AXStaticText", value: .text("a.zip"), to: 9)
        app.add(21, role, label: "Size", value: before, to: 9) { $0.canPress = true }
        app.addButton(10, "Light", to: 9)
        app.change { $0.onPress = { _, state in state.change(21) { $0.value = after } } }
        #expect(try await harness.perform(click(harness.ref(isTarget ? "Size" : "Light"))).isVerified)
    }

    /// A clock ticks once after a press that did nothing.
    @Test func aChangeElsewhereInTheWindowProvesNothing() async throws {
        app.add(8, "AXGroup")
        app.addButton(10, "Light", to: 8)
        app.add(9, "AXToolbar")
        app.add(20, "AXStaticText", value: .text("12:00"), to: 9)
        app.change { $0.onPress = { _, state in state.change(20) { $0.value = .text("12:01") } } }
        #expect(try await harness.perform(click(harness.ref("Light"))).isUnverified)
        #expect(app.pressed == [10])
    }

    @Test func aChangeBesideAButtonDirectlyInTheWindowProvesNothing() async throws {
        app.addButton(10, "Light")
        app.add(20, "AXStaticText", value: .text("12:00"))
        app.change { $0.onPress = { _, state in state.change(20) { $0.value = .text("12:01") } } }
        #expect(try await harness.perform(click(harness.ref("Light"))).isUnverified)
    }

    @Test func aRowThatIsGoneAfterItsDeleteButtonIsAnEffect() async throws {
        for (id, name) in [(Int32(10), "Alice"), (20, "Carol")] {
            app.add(id, "AXRow")
            app.add(id + 1, "AXStaticText", value: .text(name), to: id)
            app.addButton(id + 2, "Delete", to: id)
        }
        app.change { $0.onPress = { _, state in
            state.change(FakeApp.root) { $0.children = [20] }
            state.elements[10] = nil
        } }
        let ref = try #require(try await harness.observe().elements.first { $0.label == "Delete" }).ref
        #expect(try await harness.perform(click(ref)).isVerified)
    }

    enum Opening: CaseIterable { case window, closedWindow, sheet, menu }

    @Test(arguments: Opening.allCases)
    func aWindowSheetOrMenuThatOpensOrClosesIsAnEffect(opening: Opening) async throws {
        app.addButton(10, "Open")
        app.change { state in
            state.windows.append(77)
            state.onPress = { _, state in
                switch opening {
                case .window: state.windows.append(78)
                case .closedWindow: state.windows.removeLast()
                case .sheet, .menu:
                    state.elements[60] = FakeElement(attributes: AXAttributes(role: opening == .sheet ? "AXSheet" : "AXMenu"))
                    state.change(FakeApp.root) { $0.children.append(60) }
                }
            }
        }
        let result = try await harness.perform(click(harness.ref("Open")))
        #expect(result.isVerified)
        #expect(result.summary == "a window, sheet or menu opened or closed")
    }

    @Test func aWindowListThatCannotBeReadIsNoEffect() async throws {
        app.addButton(10, "Open")
        app.change { $0.onPress = { _, state in state.failures[.windows] = AXCallFailure(.failure) } }
        #expect(try await harness.perform(click(harness.ref("Open"))).isUnverified)
    }

    @Test func aChangeOfTheTargetIsProofEvenInAWindowThatChangesAllTheTime() async throws {
        app.add(10, "AXCheckBox", label: "Wrap", value: .number(0)) { $0.canPress = true }
        app.add(20, "AXStaticText", value: .number(0))
        app.change { state in
            state.beforeEach[.value] = { $0.tick(20) }
            state.onPress = { id, state in state.change(id) { $0.value = .number(1) } }
        }
        let result = try await harness.perform(click(harness.ref("Wrap")))
        #expect(result.isVerified)
        #expect(result.summary == "the element changed")
    }

    @Test func aTreeWithNewElementsAtEveryReadIsNeverActedOn() async throws {
        app.addButton(10, "Light")
        let ref = try await harness.ref("Light")
        app.change { state in
            state.beforeEach[.children] = { state in
                let id = state.elements[FakeApp.root]!.children[0]
                state.replace(id, with: id + 1)
            }
        }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
    }

    @Test func aPressThatClosesTheWindowIsVerified() async throws {
        app.addButton(10, "Close")
        app.change { $0.onPress = { _, state in
            state.elements[FakeApp.root] = nil
            state.windows = [FakeApp.humanWindow]
            (state.match, state.isListed) = (.notFound, false)
        } }
        let result = try await harness.perform(click(harness.ref("Close")))
        #expect(result.summary == "the window closed")
        #expect(result.isVerified)
    }

    @Test func aWindowThatOnlyCannotBeReadDidNotClose() async throws {
        app.addButton(10, "Close")
        app.change { $0.onPress = { _, state in state.elements[FakeApp.root] = nil } }
        #expect(try await harness.perform(click(harness.ref("Close"))).isUnverified)
    }

    @Test(arguments: [AXCallFailure(.failure), AXCallFailure(.noValue), .invalidElement])
    func anElementThatCannotBeReadOnceIsNoEffect(error: AXCallFailure) async throws {
        app.add(8, "AXGroup")
        app.addButton(10, "Light", to: 8)
        app.add(20, "AXStaticText", value: .text("off"), to: 8)
        let ref = try await harness.ref("Light")
        app.change { state in
            state.onPress = { _, state in
                // The target, the window, the group and the button are read before the text.
                state.before[.attributes] = { $0.before[.attributes] = { $0.before[.attributes] = { $0.before[.attributes] = {
                    $0.before[.attributes] = { $0.failures[.attributes] = error }
                } } } }
            }
        }
        #expect(try await harness.perform(click(ref)).isUnverified)
        #expect(app.pressed == [10])
    }

    /// One attribute answers with an error in its place. Everything else is as before.
    @Test(
        arguments: ["AXTitle", "AXDescription", "AXIdentifier", "AXEnabled", "AXSelected", "AXExpanded"],
        [AXError.failure, .cannotComplete, .invalidUIElement])
    func anAttributeThatCannotBeReadIsNoEffect(name: String, error: AXError) async throws {
        let whole: [String: AnyObject] = [
            "AXRole": "AXCheckBox" as NSString, "AXIdentifier": "id" as NSString, "AXEnabled": false as NSNumber,
            "AXSelected": true as NSNumber, "AXExpanded": true as NSNumber,
            name == "AXDescription" ? "AXDescription" : "AXTitle": "Ready" as NSString,
        ]
        var error = error
        var partial = whole
        partial[name] = AXValueCreate(.axError, &error)!
        let (before, after) = (try LiveAccessibilityCalls.attributes(from: whole), Result { try LiveAccessibilityCalls.attributes(from: partial) })
        app.add(9, "AXGroup")
        app.addButton(10, "Light", to: 9)
        app.add(20, "AXCheckBox", to: 9) { $0.attributes = before }
        let ref = try await harness.ref("Light")
        app.change { state in
            state.onPress = { _, state in
                if let after = try? after.get() { state.change(20) { $0.attributes = after } }
            }
        }
        #expect(try await harness.perform(click(ref)).isUnverified)
        #expect(app.pressed == [10])
    }

    @Test func aValueThatCannotBeReadIsNoEffect() async throws {
        app.add(10, "AXCheckBox", label: "Wrap", value: .number(0)) { $0.canPress = true }
        let ref = try await harness.ref("Wrap")
        app.change { $0.onPress = { _, state in state.failures[.value] = AXCallFailure(.failure) } }
        #expect(try await harness.perform(click(ref)).isUnverified)
    }

    @Test func anAppThatQuitsProvesNothing() async throws {
        app.addButton(10, "Light")
        app.change { $0.onPress = { _, state in state.hasQuit = true } }
        let result = try await harness.perform(click(harness.ref("Light")))
        #expect(!result.isVerified)
        #expect(result.summary != nil)
    }

    @Test func anAppThatQuitsBeforeTheFirstLookDidNotJustCloseItsWindow() async throws {
        app.addButton(10, "Light")
        app.change { $0.onPress = { _, state in state.before[.attributes] = { $0.hasQuit = true } } }
        let result = try await harness.perform(click(harness.ref("Light")))
        #expect(result.report == .clean)
        #expect(result.isUnverified)
    }

    @Test func anAppThatQuitsDuringThePressMayHaveActed() async throws {
        app.addButton(10, "Light")
        let ref = try await harness.ref("Light")
        let blocker = app.hang(.press)
        let action = harness.start(click(ref))
        try await blocker.entered()
        harness.lanes.processExited(FakeApp.pid)
        let result = try await harness.end(action)
        guard case .dispatchedUnverified? = result.error else {
            Issue.record("unexpected \(result)")
            return
        }
        blocker.open()
    }

    @Test func disabledSecureAndDeadElementsAreNotPressed() async throws {
        app.add(10, "AXButton", label: "Off") { element in
            element.canPress = true
            element.attributes.isEnabled = false
        }
        app.add(11, "AXImage", label: "Picture")
        app.addSecureField(12, "secret")
        for name in ["Off", "Picture", "Password"] {
            #expect(try await harness.perform(click(harness.ref(name))).error == .notDispatched(.unsupported))
        }
        #expect(app.pressed.isEmpty)
        #expect(harness.validity.events == 0)
    }

    @Test func aRowIsSelectedThroughItsCell() async throws {
        app.add(10, "AXRow") { row in
            row.settable = [.selected]
            row.attributes.isSelected = false
        }
        app.add(11, "AXCell", label: "Inbox", to: 10)
        #expect(try await harness.perform(click(harness.ref("Inbox"))).isVerified)
        #expect(app.sets == [10])
        // It is selected already, so a second time proves nothing.
        #expect(try await harness.perform(click(harness.ref("Inbox"))).isUnverified)
    }

    @Test func aPlanThatNeedsAGuardIsRefused() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        for plan in [HumanGuard.Plan.takeOverPointer, .holdKeys(budget: .seconds(1)), .borrowFocus(FakeApp.leased, budget: .seconds(1))] {
            #expect(try await harness.perform(click(ref), plan: plan).error == .notDispatched(.unsupported))
        }
        #expect(app.pressed.isEmpty)
    }

    // MARK: - Another element

    @Test func anElementReplacedAfterItWasObservedIsStale() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        app.change { $0.replace(10, with: 11) }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
        #expect(harness.validity.events == 0)
    }

    @Test func anElementReplacedAfterTheCheckIsNotPressed() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        harness.validity.during(1) { [app] in app.change { $0.replace(10, with: 11) } }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
    }

    @Test func anElementTakenOutOfTheWindowAfterTheCheckIsNotPressed() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        harness.validity.during(1) { [app] in
            app.change { state in
                state.change(FakeApp.root) { $0.children = [20] }
                state.change(FakeApp.humanWindow) { $0.children = [10] }
            }
        }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
    }

    @Test func aLabelChangedAfterTheCheckIsNotPressed() async throws {
        app.addButton(10, "저장")
        let ref = try await harness.ref("저장")
        harness.validity.during(1) { [app] in app.change { state in state.change(10) { $0.attributes.label = "삭제" } } }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
    }

    @Test func ofTwoElementsThatLookTheSameTheObservedOneIsPressed() async throws {
        app.add(20, "AXStaticText", value: .text("Alice"))
        app.addButton(10, "Delete")
        app.add(21, "AXStaticText", value: .text("Carol"))
        app.addButton(11, "Delete")
        let refs = try await harness.observe().elements.filter { $0.label == "Delete" }.map(\.ref)
        #expect(refs[0] != refs[1])
        _ = try await harness.perform(click(refs[1]))
        #expect(app.pressed == [11])
        // Without the second one, its reference does not fall back to the first.
        app.change { state in state.change(FakeApp.root) { $0.children = [20, 10, 21] } }
        #expect(try await harness.perform(click(refs[1])).error == .notDispatched(.staleElement))
        #expect(app.pressed == [11])
    }

    @Test func aReferenceOfAnotherWindowOrAnInventedOneIsStale() async throws {
        addLamp()
        _ = try await harness.observe()
        for token in ["e999", "menu1", ""] {
            #expect(try await harness.perform(click(ElementRef(token: token))).error == .notDispatched(.staleElement))
        }
        #expect(app.pressed.isEmpty)
    }

    @Test func aWindowElementOtherThanTheObservedOneIsStale() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        app.change { $0.match = .one(FakeApp.window(FakeApp.humanWindow)) }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.staleElement))
        for match in [WindowMatch<AXWindow>.notFound, .changed] {
            app.change { $0.match = match }
            #expect(try await harness.perform(click(ref)).error == .notDispatched(.staleElement))
        }
        app.change { $0.match = .ambiguous }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.ambiguousWindow))
        #expect(app.pressed.isEmpty)
    }

    @Test func asksAgainWhenTheWindowIsChanging() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        app.change { $0.matches = [.changed, .changed] }
        #expect(try await harness.perform(click(ref)).isVerified)
        #expect(app.pressed == [10])
    }

    // MARK: - The human

    @Test func theFocusedWindowOfTheFrontAppIsNeverTouched() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        harness.putPersonIntoTheSameApp()
        app.change { $0.personEnters() }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.humanPresent))
        // Any one sign that the app may be in front is enough.
        app.change { $0.isFrontmost = false }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.humanPresent))
        harness.focus.move(to: .unknown(frontApp: nil))
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.humanPresent))
        harness.focus.move(to: .window(WindowRef(pid: 999, windowID: 1)))
        app.change { $0.isFrontmost = true }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.humanPresent))
        #expect(app.pressed.isEmpty)
        app.change { $0.isFrontmost = false }
        #expect(try await harness.perform(click(ref)).isVerified)
    }

    @Test func aHumanWhoArrivesAfterTheCheckStopsThePress() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        harness.validity.during(1) { [app] in app.change { $0.personEnters() } }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.humanPresent))
        #expect(app.pressed.isEmpty)
    }

    @Test func aHumanInASheetOfTheWindowIsInTheWindow() async throws {
        addLamp()
        app.add(40, "AXSheet")
        let ref = try await harness.ref("Light")
        app.change { ($0.isFrontmost, $0.focused) = (true, 40) }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.humanPresent))
    }

    @Test func aPressThatMovesTheFocusIsReported() async throws {
        addLamp()
        harness.putPersonIntoTheSameApp()
        app.change { state in state.change(10) { $0.attributes.role = "AXDisclosureTriangle" } }
        let ref = try await harness.ref("Light")
        app.change { $0.onPress = { _, state in
            state.focused = FakeApp.root
            state.change(20) { $0.value = .text("on") }
        } }
        #expect(try await harness.perform(click(ref)).report == .violated([.keyWindow]))
    }

    @Test func aPressThatActivatesTheAppIsReported() async throws {
        addLamp()
        harness.focus.move(to: .window(WindowRef(pid: 999, windowID: 1)))
        app.change { state in
            state.isFrontmost = false
            state.onPress = { _, state in
                state.isFrontmost = true
                state.change(20) { $0.value = .text("on") }
            }
        }
        #expect(try await harness.perform(click(harness.ref("Light"))).report == .violated([.activation]))
    }

    @Test func nothingIsClaimedAboutTheHumanWhenTheAppDoesNotSay() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        app.change { $0.onPress = { _, state in state.failures[.focusedWindow] = .cannotComplete } }
        guard case .dispatchedUnverified? = try await harness.perform(click(ref)).error else {
            Issue.record("a report was made up")
            return
        }
    }

    // MARK: - Expected conditions

    @Test func anExpectedConditionProvesOnlyWhatDidNotHoldBefore() async throws {
        app.addButton(10, "Light")
        app.add(20, "AXStaticText", value: .text("off"))
        let ref = try await harness.ref("Light")
        #expect(try await harness.perform(click(ref, expect: Condition(.textPresent, text: "off"))).isUnverified)
        app.change { $0.onPress = { _, state in state.change(20) { $0.value = .text("on") } } }
        let result = try await harness.perform(click(ref, expect: Condition(.textPresent, text: "on")))
        #expect(result.isVerified)
        #expect(result.summary == "the expected condition holds")
    }

    @Test func anotherEffectThanTheExpectedOneIsSaidToBeAnother() async throws {
        addLamp()
        let result = try await harness.perform(click(harness.ref("Light"), expect: Condition(.textPresent, text: "sent")))
        #expect(result.summary == "what is around the element changed, but the expected condition was not met by the action")
        #expect(result.isVerified)
    }

    @Test func anExpectedConditionProvesAnActionInAWindowThatChangesAllTheTime() async throws {
        app.addButton(10, "Light")
        app.add(20, "AXStaticText", value: .number(0))
        app.change { state in
            state.beforeEach[.value] = { $0.tick(20) }
            state.onPress = { _, state in
                state.elements[21] = FakeElement(attributes: AXAttributes(role: "AXStaticText"), value: .text("sent"))
                state.change(FakeApp.root) { $0.children.append(21) }
            }
        }
        #expect(try await harness.perform(click(harness.ref("Light"), expect: Condition(.textPresent, text: "sent"))).isVerified)
    }

    @Test func aGoneElementOfTheConditionMakesTheActionUncertain() async throws {
        addLamp()
        app.add(30, "AXGroup", label: "Dialog")
        app.change { $0.onPress = { _, state in
            state.change(20) { $0.value = .text("on") }
            state.replace(30, with: 31)
        } }
        let elements = try await harness.observe().elements
        let dialog = try #require(elements.first { $0.label == "Dialog" }).ref
        let ref = try #require(elements.first { $0.label == "Light" }).ref
        #expect(try await harness.perform(click(ref, expect: Condition(.textAbsent, text: "Dialog", within: dialog))).isUnverified)
        #expect(app.pressed == [10])
        // Gone before the action, nothing is pressed.
        #expect(
            try await harness.perform(click(ref, expect: Condition(.textAbsent, text: "x", within: dialog))).error
                == .notDispatched(.staleElement))
        #expect(app.pressed == [10])
    }

    @Test(arguments: ["hunter2", "wrong"])
    func anActionRevealsNothingAboutASecureField(guess: String) async throws {
        app.addButton(10, "Light")
        app.addSecureField(20, "")
        app.change { $0.onPress = { _, state in state.change(20) { $0.value = .text("hunter2") } } }
        let elements = try await harness.observe().elements
        let field = try #require(elements.first { $0.label == "Password" }).ref
        let ref = try #require(elements.first { $0.label == "Light" }).ref
        for within in [field, nil] {
            let result = try await harness.perform(click(ref, expect: Condition(.textPresent, text: guess, within: within)))
            #expect(result.isUnverified)
            #expect(result.summary == "the expected condition was not met by the action, and no change was seen at the element or around it")
        }
        #expect(app.change { $0.secretReads } == 0)
    }

    // MARK: - Text

    @Test(arguments: ["한글 조합", "👩‍💻🇰🇷", "one\ntwo\r\nthree", "e\u{301}"])
    func textIsInsertedAtTheCaret(text: String) async throws {
        app.addField(10, "처음 끝", caret: NSRange(location: 3, length: 0))
        let result = try await harness.perform(type(text, harness.ref("AXTextArea")))
        #expect(result.isVerified)
        #expect(app.text(10) == "처음 " + text + "끝")
        #expect(app.count(.set) == 1)
        #expect(result.summary?.contains(text) == false)
    }

    @Test func theCaretCountsInUTF16Units() async throws {
        app.addField(10, "👩‍💻x", caret: NSRange(location: ("👩‍💻" as NSString).length, length: 1))
        #expect(try await harness.perform(type("y", harness.ref("AXTextArea"))).isVerified)
        #expect(app.text(10) == "👩‍💻y")
    }

    @Test func aFieldWithoutACaretGetsTheTextAtItsEnd() async throws {
        app.add(10, "AXTextField", value: .text("ab")) { $0.settable = [.value] }
        #expect(try await harness.perform(type("c", harness.ref("AXTextField"))).isVerified)
        #expect(app.text(10) == "abc")
    }

    @Test func textStoredInAnotherNormalizationIsTheSameText() async throws {
        app.addField(10, "", caret: NSRange(location: 0, length: 0))
        app.change { $0.onSet = { id, _, content, state in
            state.change(id) { $0.value = .text(content.string.decomposedStringWithCanonicalMapping) }
        } }
        #expect(try await harness.perform(type("한글", harness.ref("AXTextArea"))).isVerified)
    }

    @Test(arguments: ["", "ab", "abcd"])
    func textThatReadsBackDifferentlyIsNotVerified(stored: String) async throws {
        app.addField(10, "", caret: NSRange(location: 0, length: 0))
        app.change { $0.onSet = { id, _, _, state in state.change(id) { $0.value = .text(stored) } } }
        #expect(try await harness.perform(type("abc", harness.ref("AXTextArea"))).isUnverified)
    }

    @Test func textThatWasThereBeforeProvesNothing() async throws {
        app.addField(10, "abc", caret: NSRange(location: 0, length: 3))
        #expect(try await harness.perform(type("abc", harness.ref("AXTextArea"))).isUnverified)
    }

    @Test func textIsNeverInsertedIntoASecureField() async throws {
        app.addSecureField(10, "")
        #expect(try await harness.perform(type("x", harness.ref("Password"))).error == .notDispatched(.unsupported))
        // A field that turned secure after it was observed is another one.
        app.addField(11, "", caret: NSRange(location: 0, length: 0))
        let ref = try await harness.ref("AXTextArea")
        harness.validity.during(1) { [app] in app.change { state in state.change(11) { $0.attributes.isSecure = true } } }
        #expect(try await harness.perform(type("x", ref)).error == .notDispatched(.staleElement))
        #expect(app.sets.isEmpty)
        #expect(app.change { $0.secretReads } == 0)
    }

    @Test func textGoesOnlyIntoText() async throws {
        app.add(10, "AXSlider", value: .number(1)) { $0.settable = [.value] }
        app.addField(11, "ab", caret: NSRange(location: 5, length: 0))
        for role in ["AXSlider", "AXTextArea"] {
            #expect(try await harness.perform(type("x", harness.ref(role))).error == .notDispatched(.unsupported))
        }
        #expect(app.sets.isEmpty)
    }

    // MARK: - Scroll

    @Test func scrollsByPointsInBothDirections() async throws {
        addScrollArea()
        let result = try await harness.perform(.scroll(.element(harness.ref("Page")), dx: 100, dy: 250))
        #expect(result.isVerified)
        #expect(app.change { $0.elements[32]!.value } == .number(0.25))
        #expect(app.change { $0.elements[33]!.value } == .number(0.25))
        #expect(harness.validity.events == 2)
    }

    @Test func scrollingPastTheEndDoesNothing() async throws {
        addScrollArea(position: 1)
        #expect(try await harness.perform(.scroll(.element(harness.ref("Page")), dx: 0, dy: 10)).isUnverified)
        #expect(app.sets.isEmpty)
        #expect(harness.validity.events == 0)
    }

    @Test func aScrollPositionThatDidNotFollowIsNotVerified() async throws {
        addScrollArea(position: 0.5)
        app.change { $0.onSet = { id, _, _, state in state.change(id) { $0.value = .number(0.4) } } }
        #expect(try await harness.perform(.scroll(.element(harness.ref("Page")), dx: 0, dy: 10)).isUnverified)
    }

    @Test func aWindowWithoutScrollBarsIsNotScrolled() async throws {
        app.addButton(10, "Light")
        #expect(
            try await harness.perform(.scroll(.element(harness.ref("Light")), dx: 0, dy: 10)).error == .notDispatched(.unsupported))
    }

    // MARK: - Several steps, stops and releases

    @Test func aStopBetweenTwoStepsPreventsTheSecond() async throws {
        addScrollArea()
        harness.validity.refuse(from: 2, with: .stopped)
        #expect(try await harness.perform(.scroll(.element(harness.ref("Page")), dx: 10, dy: 10)).error == .stopped)
        #expect(app.sets == [32])
    }

    @Test func aHumanWhoArrivesBetweenTwoStepsPreventsTheSecond() async throws {
        addScrollArea()
        let ref = try await harness.ref("Page")
        app.change { $0.onSet = { id, attribute, content, state in
            state.change(id) { $0.apply(attribute, content) }
            // After the read that ends the first step.
            state.before[.match] = { $0.personEnters() }
        } }
        guard case .dispatchedUnverified? = try await harness.perform(.scroll(.element(ref), dx: 10, dy: 10)).error else {
            Issue.record("the first step has taken effect")
            return
        }
        #expect(app.sets == [32])
    }

    @Test func aRefusedPermitPressesNothing() async throws {
        addLamp()
        for error in [ActionError.stopped, .deadline] {
            harness.validity.refuse(from: 1, with: error)
            #expect(try await harness.perform(click(harness.ref("Light"))).error == error)
        }
        #expect(app.pressed.isEmpty)
        try await harness.release()
    }

    @Test func aReleaseWaitsForAStepThatHasBegunToAct() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        let blocker = app.hang(.press)
        let action = harness.start(click(ref))
        try await blocker.entered()
        harness.clock.advance(by: Harness.timeout)
        guard case .dispatchedUnverified? = try await harness.end(action).error else {
            Issue.record("a press that hangs may still act")
            return
        }
        let release = Task { try await harness.release() }
        try await harness.releaseIsWaiting()
        blocker.open()
        try await release.value
        #expect(app.pressed == [10])
        try await harness.release()
    }

    @Test func aReleaseDropsAStepThatHasNotBegunToAct() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        let blocker = Blocker()
        harness.validity.during(1) { [app] in app.change { $0.blockers[.focusedWindow] = blocker } }
        let action = harness.start(click(ref))
        try await blocker.entered()
        let release = Task { try await harness.release() }
        try await harness.releaseIsWaiting()
        blocker.open()
        try await release.value
        #expect(try await harness.end(action).error == .stopped)
        #expect(app.pressed.isEmpty)
    }

    @Test func aStepThatWasGivenUpNeverActsLater() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        let blocker = Blocker()
        harness.validity.during(1) { [app] in app.change { $0.blockers[.focusedWindow] = blocker } }
        let action = harness.start(click(ref))
        try await blocker.entered()
        harness.clock.advance(by: Harness.timeout)
        #expect(try await harness.end(action).error == .notDispatched(.unsupported))
        blocker.open()
        try await harness.release()
        #expect(app.pressed.isEmpty)
    }

    @Test func aReleaseDoesNotWaitForAnotherSeat() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        let blocker = app.hang(.press)
        let action = harness.start(click(ref))
        try await blocker.entered()
        try await within { [driver = harness.driver] in await driver.releaseAll(seat: Harness.otherSeat) }
        blocker.open()
        #expect(try await harness.end(action).isVerified)
    }

    @Test func anAppThatDoesNotAnswerIsNotActedOn() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        app.change { $0.failures[.match] = .cannotComplete }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.unsupported))
        app.change { state in
            state.isTrusted = false
            state.failures[.match] = .cannotComplete
        }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.permissionMissing))
        #expect(app.pressed.isEmpty)
        #expect(harness.validity.events == 0)
    }
}
