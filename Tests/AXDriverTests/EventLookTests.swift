import CoreGraphics
import SeatCore
import SystemKit
import Testing
@testable import AXDriver

/// What the driver for events is told before it clicks or scrolls at a place.
@Suite struct EventLookTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    /// A view that accessibility can neither press nor select.
    private func addCanvas(_ role: String = "AXGroup") {
        app.add(10, role, label: "Canvas")
        app.change { $0.hit = 10 }
    }

    private func look(
        _ kind: AXEventKind = .click, at target: Target? = nil, expect: Condition? = nil, mustBeUnchanged: Bool = false
    ) async throws -> Result<AXEventLook, ActionError> {
        let place = if let target { target } else { Target.element(try await harness.ref("Canvas")) }
        return try await within { [harness] in
            do throws(ActionError) {
                return .success(try await harness.driver.look(
                    before: kind, at: place, in: FakeApp.leased, expect: expect, mustBeUnchanged: mustBeUnchanged, until: harness.clock.now + Harness.timeout))
            } catch { return .failure(error) }
        }
    }

    private func again(_ look: AXEventLook) async throws -> Result<AXEventLook, ActionError> {
        try await within { [harness] in
            do throws(ActionError) { return .success(try await look.again(until: harness.clock.now + Harness.timeout)) } catch { return .failure(error) }
        }
    }

    private func effect(_ look: AXEventLook) async throws -> Bool {
        let proof = try await within { [harness] in await look.effect(until: harness.clock.now + Harness.timeout) }
        if case .verified = proof { return true }
        return false
    }

    private func error(_ result: Result<AXEventLook, ActionError>) -> ActionError? {
        if case .failure(let error) = result { error } else { nil }
    }

    @Test func aViewThatCannotBePressedIsFoundAtItsMiddle() async throws {
        addCanvas()
        let look = try await look().get()
        #expect(look.point == CGPoint(x: 50, y: 30))
        #expect(app.change { $0.askedPoint } == CGPoint(x: 550, y: 60))
        #expect(app.pressed.isEmpty && app.sets.isEmpty && harness.validity.events == 0)
    }

    @Test func aPointIsTakenAsItIs() async throws {
        addCanvas()
        _ = try await harness.observe()
        #expect(try await look(at: .point(WindowPoint(x: 12, y: 25))).get().point == CGPoint(x: 12, y: 25))
    }

    /// What `ProbeDriver events --same-app` relies on: accessibility can only read the canvas, and nothing in this look
    /// would stop an event. So only the driver for events can refuse it there, by not offering it.
    @Test func inTheAppOfThePersonTheLookDoesNotRefuseAPlainView() async throws {
        app.add(10, "AXStaticText", label: "Canvas", value: .text("Clicks: 0"))
        app.change { $0.hit = 10 }
        harness.putPersonIntoTheSameApp()
        _ = try await harness.observe()
        let point = Target.point(WindowPoint(x: 12, y: 25))
        #expect(try await error(look(at: point)) == nil)
        #expect(try await harness.perform(.click(point)).error == .notDispatched(.unsupported))
    }

    @Test func onlyAChangeAtTheViewProvesTheClick() async throws {
        addCanvas()
        let first = try await look().get()
        let last = try await again(first).get()
        #expect(try await !effect(last))
        #expect(first.identity == last.identity)
        app.change { $0.tick(10) }
        #expect(try await effect(last))
    }

    /// As an agent names what a click should lead to, where the change itself proves nothing.
    @Test func aCountThatWasExpectedProvesTheClickAndAnotherOneDoesNot() async throws {
        app.add(10, "AXStaticText", label: "Canvas", value: .text("Clicks: 12"))
        app.change { $0.hit = 10 }
        let look = try await look(expect: Condition(.textPresent, text: "Clicks: 13")).get()
        #expect(try await !effect(look))
        app.change { $0.change(10) { $0.value = .text("Clicks: 14") } }
        let wrong = try await within { [harness] in await look.effect(until: harness.clock.now + Harness.timeout) }
        app.change { $0.change(10) { $0.value = .text("Clicks: 13") } }
        let right = try await within { [harness] in await look.effect(until: harness.clock.now + Harness.timeout) }
        #expect(wrong != right && right == .verified(Observation("the expected condition holds")))
    }

    @Test(arguments: ["AXPopUpButton", "AXMenuButton", "AXComboBox", "AXMenuItem", "AXMenuBarItem"])
    func whatOpensAMenuIsNeverClicked(_ role: String) async throws {
        addCanvas(role)
        #expect(try await error(look()) == .notDispatched(.unsupported))
    }

    @Test(arguments: ["AXPopUpButton", "AXMenuButton", "AXComboBox", "AXMenuItem", "AXMenuBarItem"], [true, false])
    func whatOpensAMenuIsNotClickedThroughAnotherView(_ role: String, isUnderThePoint: Bool) async throws {
        let (outer, inner) = isUnderThePoint ? ("AXGroup", role) : (role, "AXGroup")
        app.add(9, outer, label: isUnderThePoint ? "Canvas" : nil)
        app.add(10, inner, label: isUnderThePoint ? nil : "Canvas", to: 9)
        app.change { $0.hit = 10 }
        #expect(try await error(look()) == .notDispatched(.unsupported))
        #expect(try await error(look(.scroll)) == nil)
    }

    @Test func anotherControlAtThePointIsNotClicked() async throws {
        addCanvas()
        app.addButton(11, "Delete", to: 10)
        app.add(12, "AXStaticText", label: "Text", to: 10)
        for (hit, isClicked) in [(12, true), (11, false), (nil, false), (FakeApp.humanWindow, false), (FakeApp.root, false)] as [(Int32?, Bool)] {
            app.change { $0.hit = hit }
            #expect(try await error(look()) == (isClicked ? nil : .notDispatched(.otherControl)), "\(String(describing: hit))")
        }
        app.change { $0.hit = 11 }
        #expect(try await error(look(.scroll)) == nil, "scrolling over a control does it no harm")
    }

    @Test func aPartOfAnotherControlIsNotClicked() async throws {
        app.addButton(9, "Row")
        app.add(10, "AXGroup", label: "Canvas", to: 9)
        app.change { $0.hit = 10 }
        #expect(try await error(look()) == .notDispatched(.otherControl))
    }

    /// The button is what accessibility refuses too, and the engine then asks the next driver.
    @Test func aButtonWaitsForItsWindowToBeTheMainOneAndAPlainViewDoesNot() async throws {
        addCanvas()
        app.change { $0.main = FakeApp.humanWindow }
        #expect(try await error(look()) == nil)
        app.change { $0.change(10) { $0.canPress = true } }
        #expect(try await error(look()) == .notDispatched(.commandGoesElsewhere))
    }

    @Test func aPasswordFieldAndADisabledViewAreNotClicked() async throws {
        app.addSecureField(20, "hunter2")
        app.change { $0.hit = 20 }
        #expect(try await error(look(at: .element(harness.ref("Password")))) == .notDispatched(.unsupported))
        addCanvas()
        app.change { $0.change(10) { $0.attributes.isEnabled = false } }
        #expect(try await error(look()) == .notDispatched(.unsupported))
    }

    @Test func aChangeBetweenTheLooksEndsIt() async throws {
        let changes: [@Sendable (inout FakeApp.State) -> Void] = [
            { $0.change(10) { $0.attributes.label = "Other" } },
            { $0.change(10) { $0.attributes.frame = CGRect(x: 510, y: 90, width: 80, height: 20) } },
            { $0.elements[FakeApp.root]!.children = [] },
        ]
        for change in changes {
            let test = EventLookTests()
            test.addCanvas()
            let first = try await test.look().get()
            test.app.change(change)
            #expect(try await test.error(test.again(first)) == .notDispatched(.staleElement))
        }
        let test = EventLookTests()
        test.addCanvas()
        let first = try await test.look().get()
        test.app.change { $0.hit = FakeApp.humanWindow }
        #expect(try await test.error(test.again(first)) == .notDispatched(.otherControl))
    }

    /// After an approval, also a text that does not tell the view from others.
    @Test(arguments: [AXEventKind.click, .scroll], [true, false])
    func theTextsAroundTheViewAreComparedWhenTheyMustBeUnchanged(_ kind: AXEventKind, mustBeUnchanged: Bool) async throws {
        app.add(40, "AXGroup")
        app.add(41, "AXStaticText", value: .text("Alice"), to: 40)
        app.add(9, "AXGroup")
        app.add(11, "AXStaticText", value: .text("Draft"), to: 9)
        app.add(10, "AXGroup", label: "Canvas", to: 9)
        app.change { $0.hit = 10 }
        let ref = try await harness.ref("Canvas")
        if mustBeUnchanged { #expect(try await error(look(kind, at: .element(ref), mustBeUnchanged: true)) != nil, "nobody has judged it yet") }
        _ = try await harness.signals(ref)
        let first = try await look(kind, at: .element(ref), mustBeUnchanged: mustBeUnchanged).get()
        let same = try await again(first).get()
        #expect([first.texts, same.texts] == (mustBeUnchanged ? [.compared, .compared] : [.notCompared, .notCompared]))
        app.change { $0.change(41) { $0.value = .text("Bob") } }
        #expect(try await error(again(first)) == (mustBeUnchanged ? .notDispatched(.surroundingsChanged) : nil))
    }

    /// A slow app does not make the texts old, because nothing is asked of it after they were compared.
    @Test(arguments: [true, false]) func theTextsAreFreshHoweverLongTheRestOfTheLookTakes(mustBeUnchanged: Bool) async throws {
        addCanvas()
        let ref = try await harness.ref("Canvas")
        _ = try await harness.signals(ref)
        let first = try await look(at: .element(ref), mustBeUnchanged: mustBeUnchanged).get()
        app.change { state in
            for call in [FakeApp.Call.focusedWindow, .attributes, .canPress] {
                state.beforeEach[call] = { [clock = harness.clock] _ in clock.advance(by: .milliseconds(5)) }
            }
        }
        let before = harness.clock.now
        let last = try await again(first).get()
        #expect(harness.clock.now.sinceOrigin - before.sinceOrigin > .milliseconds(20), "the rest of the look took a while")
        #expect(last.textsReadAt == harness.clock.now)
    }

    @Test func aTextThatChangesDuringTheLastQuestionsStopsTheEvent() async throws {
        app.add(9, "AXGroup")
        app.add(11, "AXStaticText", value: .text("Draft"), to: 9)
        app.add(10, "AXGroup", label: "Canvas", to: 9)
        app.change { $0.hit = 10 }
        let ref = try await harness.ref("Canvas")
        _ = try await harness.signals(ref)
        let first = try await look(at: .element(ref), mustBeUnchanged: true).get()
        app.change { $0.beforeEach[.focusedWindow] = { $0.change(11) { $0.value = .text("Final") } } }
        #expect(try await error(again(first)) == .notDispatched(.surroundingsChanged))
    }

    /// By a point, as `ProbeDriver events` clicks. The names say where it ended and what was there, and no text.
    @Test(arguments: [(10, .comparePlace, nil), (nil, .whatIsThere, "nothing"), (FakeApp.humanWindow, .whatIsThere, "AXWindow")]
        as [(Int32?, EventTrail.Check, String?)])
    func theTrailNamesTheCheckThatRefused(hit: Int32?, last: EventTrail.Check, role: String?) async throws {
        addCanvas()
        let trail = EventTrail(clock: harness.clock)
        let driver = AccessibilityDriver(
            calls: app, windows: app, focus: harness.focus, lanes: harness.lanes, clock: harness.clock, trail: trail)
        _ = try await within { try await driver.observe(FakeApp.leased) }
        app.change { $0.hit = hit }
        trail.begin()
        let refusal = try await within { [clock = harness.clock] in
            do throws(ActionError) {
                let until = clock.now + Harness.timeout, point = Target.point(WindowPoint(x: 12, y: 25))
                _ = try await driver.look(before: .click, at: point, in: FakeApp.leased, expect: nil, mustBeUnchanged: false, until: until).again(until: until)
                return nil as ActionError?
            } catch { return error }
        }
        #expect(refusal == (role == nil ? nil : .notDispatched(.staleElement)))
        #expect(trail.steps.last?.check == last && trail.steps.last?.role == role, "\(trail.steps)")
        #expect(!"\(trail.steps)".contains("Canvas"))
        trail.reach(.whatIsThere, role: "AX my secret")
        #expect(trail.steps.last?.role == "other")
    }

    @Test func aScrollIsProvenOnlyByThePositionOfTheBar() async throws {
        addCanvas()
        let unknown = try await look(.scroll).get()
        app.change { $0.tick(10) }
        #expect(try await !effect(unknown), "there is no bar")

        app.add(30, "AXScrollBar", value: .number(0.25))
        app.change { $0.change(10) { $0.links[.verticalScrollBar] = 30 } }
        let look = try await look(.scroll).get()
        #expect(try await !effect(look))
        app.change { $0.change(30) { $0.value = .number(0.5) } }
        #expect(try await effect(look))
    }
}
