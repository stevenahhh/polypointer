import ApplicationServices
import SeatCore
import SeatEngine
import Testing
@testable import AXDriver
@testable import MCPHost
@testable import PolypointerApp
@testable import SystemKit

/// The adapter over the real driver and an app that is a fake.
@MainActor
@Suite struct AccessibilityReaderTests {
    private static func reader(_ app: FakeAccessibleApp) throws -> (reader: AccessibilityReader, desk: TestApp) {
        let desk = try TestApp()
        return (AccessibilityReader(driver: app.driver(desk.services, desk.clock)), desk)
    }

    private static func ref(_ label: String, _ reader: AccessibilityReader) async throws -> Target {
        .element(try #require(try await reader.elements(of: Desk.first).all.first { $0.label == label }).ref)
    }

    private static func facts(_ label: String, in app: FakeAccessibleApp) async throws -> TargetFacts {
        let (reader, desk) = try reader(app)
        defer { withExtendedLifetime(desk) {} }
        let answer = await reader.facts(about: try await ref(label, reader), in: Desk.first)
        guard case .known(let facts) = answer else {
            Issue.record("the driver says \(answer)")
            throw TimedOut()
        }
        return facts
    }

    private static func level(_ intent: (Target) -> Intent, _ label: String, in app: FakeAccessibleApp) async throws -> RiskLevel {
        let (reader, desk) = try reader(app)
        let context = OfferContext(seat: try await desk.host.engine.openSeat(), window: Desk.first, proximity: .otherApp)
        let classifier = TargetClassifier(drivers: Drivers(readers: [reader]))
        return await classifier.classify(intent(try await ref(label, reader)), context: context, by: .accessibility).level
    }

    @Test func anElementWhoseNameCannotBeReadIsListedWithoutAName() async throws {
        let app = FakeAccessibleApp()
        app.add(70, .init(role: "AXTextArea", value: .text("abc"), isField: true))
        app.addButton(71, "Save")
        let (reader, desk) = try Self.reader(app)
        defer { withExtendedLifetime(desk) {} }
        let all = try await reader.elements(of: Desk.first).all
        let area = try #require(all.first { $0.role == "AXTextArea" })
        #expect(area.label == nil && area.isNameUnanswered)
        #expect(all.first { $0.label == "Save" }?.isNameUnanswered == false)
    }

    /// A button in a toolbar beside one that is not.
    private static func app() -> FakeAccessibleApp {
        let app = FakeAccessibleApp()
        app.add(20, .init(role: "AXToolbar"))
        app.addButton(21, "Save", to: 20)
        app.addButton(30, "Search")
        return app
    }

    enum Spoiler: CaseIterable { case webContent, unreadParent, password, defaultButton, row, noToolbar }

    @Test(arguments: Spoiler.allCases)
    func aKnownNameAsksOnceTheDriverSaysOneThingAgainstIt(_ spoiler: Spoiler) async throws {
        let click: (Target) -> Intent = { .click($0) }
        #expect(try await Self.level(click, "Save", in: Self.app()) == .safe)
        let app = Self.app()
        switch spoiler {
        case .webContent: app.change(20) { $0.role = "AXWebArea" }
        case .unreadParent: app.change(21) { $0.parent = 99 }
        case .password: app.add(40, .init(role: "AXTextField", subrole: "AXSecureTextField", label: "Password", isField: true))
        case .defaultButton: app.setDefaultButton(21)
        case .row:
            app.change(20) { $0.role = "AXRow" }
            app.add(22, .init(role: "AXStaticText", value: .text("Invoice")), to: 20)
        case .noToolbar: app.change(20) { $0.role = "AXGroup" }
        }
        #expect(try await Self.level(click, "Save", in: app) > .safe)
    }

    @Test func aSheetOverTheWindowIsNamed() async throws {
        let app = Self.app()
        app.add(90, .init(role: "AXSheet"))
        let (reader, desk) = try Self.reader(app)
        defer { withExtendedLifetime(desk) {} }
        #expect(try await reader.elements(of: Desk.first).blockedBy == .sheet)
    }

    @Test func everythingTheDriverSaysArrives() async throws {
        let plain = try await Self.facts("Search", in: Self.app())
        #expect(plain.role == "AXButton" && plain.label == "Search" && !plain.identity.isEmpty)
        #expect(plain.inItem == false && plain.inDialogOrBar == false && plain.isSecure == false)
        #expect(plain.isDefaultButton == false && plain.submitsForm == false && plain.takesInsertedText == false)
        if case .none = plain.form {} else { Issue.record("a form is reported") }
        #expect(plain.roleOrigin == nil)
        #expect(try await Self.facts("Save", in: Self.app()).inDialogOrBar == true)

        let app = Self.app()
        app.setDefaultButton(30)
        app.change(20) { $0.role = "AXRow" }
        app.add(22, .init(role: "AXStaticText", value: .text("Invoice")), to: 20)
        let row = try await Self.facts("Save", in: app)
        #expect(row.inItem == true && row.surroundings.texts == ["Invoice"])
        #expect(try await Self.facts("Search", in: app).isDefaultButton == true)
        #expect(RiskTarget(row).form?.defaultButtonLabel == "Search")
    }

    @Test func textGoesIntoAFieldWithoutAskingButNotIntoWebContent() async throws {
        let type: (Target) -> Intent = { .typeText("hello", into: $0) }
        let app = Self.app()
        app.add(40, .init(role: "AXTextField", label: "Name", isField: true))
        #expect(try await Self.level(type, "Name", in: app) == .safe)
        let page = Self.app()
        page.change(20) { $0.role = "AXWebArea" }
        page.add(40, .init(role: "AXTextField", label: "Name", isField: true), to: 20)
        #expect(try await Self.level(type, "Name", in: page) > .safe)
    }

    /// Whatever the driver leaves open stays open.
    @Test func whatTheDriverCannotSayTakesTheRiskyValue() {
        let target = RiskTarget(TargetFacts(TargetSignals(
            role: "AXButton", label: nil, visibleText: nil, surroundings: .unknown, surroundingsWithValues: .unknown, isInListItem: nil, isInDialogOrBar: nil,
            isInWebContent: nil, isSecure: true, takesInsertedText: false, isDefaultButton: true, defaultButtonLabel: nil,
            isInForm: false, asksPassword: nil, identity: "a1"
        )))
        #expect(target.surroundings == .unknown && target.inItem == .unknown && target.inDialogOrBar == .unknown)
        #expect(target.roleOrigin == .page && target.submitsForm && target.isSecure)
        #expect(target.form == RiskTarget.Form(asksPassword: true, asksPayment: true, defaultButtonLabel: nil))
    }

    enum Trouble: CaseIterable { case tooLarge, ambiguousWindow, tabNotSelected, tabBar }

    @Test(arguments: Trouble.allCases) func whyNothingCanBeDoneThereArrives(_ trouble: Trouble) async throws {
        let app = Self.app(), desk = try TestApp(), clock = SkippingClock(desk.clock)
        app.add(50, .init(role: "AXTabGroup"))
        app.add(51, .init(role: "AXRadioButton", label: "Other", canPress: true), to: 50)
        let reader = AccessibilityReader(driver: app.driver(desk.services, clock))
        if trouble == .tabNotSelected { desk.selectTab(Desk.first) }
        let target = try await Self.ref(trouble == .tabBar ? "Other" : "Search", reader)
        switch trouble {
        case .tooLarge: clock.step.set(.seconds(3))
        case .ambiguousWindow:
            let twin = AXWindow(element: AXElement(AXUIElementCreateApplication(9)), title: "A", frame: Desk.frame(1))
            desk.accessibility.show([Desk.shownFirst, twin], pid: Desk.first.pid)
        case .tabNotSelected: desk.selectTab(Desk.second)
        case .tabBar: break
        }
        let answer = await reader.facts(about: target, in: Desk.first)
        switch (trouble, answer) {
        case (.tooLarge, .tooLarge), (.ambiguousWindow, .ambiguousWindow), (.tabNotSelected, .tabNotSelected), (.tabBar, .tabBar): break
        default: Issue.record("the driver says \(answer)")
        }
    }

    @Test func buttonsInRowsThatNothingTellsApartAreIndistinct() async throws {
        let app = FakeAccessibleApp()
        app.add(40, .init(role: "AXTable"))
        for row in [Int32(50), 60] {
            app.add(row, .init(role: "AXRow"), to: 40)
            app.addButton(row + 1, "Delete", to: row)
        }
        let (reader, desk) = try Self.reader(app)
        let refs = try await reader.elements(of: Desk.first).all.filter { $0.label == "Delete" }.map(\.ref)
        #expect(refs.count == 2)
        for ref in refs {
            guard case .indistinct = await reader.facts(about: .element(ref), in: Desk.first) else {
                Issue.record("one of them is told apart")
                continue
            }
        }
        withExtendedLifetime(desk) {}
    }

    @Test(arguments: [
        (.permissionMissing, .permissionMissing), (.windowGone, .windowGone), (.ambiguousWindow, .ambiguousWindow),
        (.staleElement, .staleElement), (.indistinctElement, .indistinctElement), (.notReadable, .notReadable),
        (.windowOnOtherSpace, .windowOnOtherSpace),
    ] as [(AXPerceptionError, PerceptionError)])
    func everyFailedReadHasItsAnswer(_ error: AXPerceptionError, _ answer: PerceptionError) {
        #expect(PerceptionError(error) == answer)
    }
}

/// Goes on by `step` whenever somebody asks for the time.
private final class SkippingClock: EngineClock {
    let step = Shared(Duration.zero)
    private let ahead = Shared(Duration.zero)
    private let clock: any EngineClock

    init(_ clock: any EngineClock) { self.clock = clock }

    var now: Moment {
        ahead.set(ahead.value + step.value)
        return clock.now + ahead.value
    }

    func sleep(until deadline: Moment) async throws { try await clock.sleep(until: Moment(sinceOrigin: deadline.sinceOrigin - ahead.value)) }
}
