import SeatCore
import Synchronization
import Testing
@testable import SeatEngine

private let click = Fixture.click

/// Shows one control, which a test can change.
private final class Page: RiskTargetResolving {
    private let shown: Mutex<RiskTarget>

    init(_ target: RiskTarget) { shown = Mutex(target) }

    func resolve(_ target: Target?, in window: WindowRef) async -> RiskTarget? { shown.withLock { $0 } }
    func show(_ target: RiskTarget) { shown.withLock { $0 = target } }
}

private func link(
    _ label: String = "World news", site: String? = "https://a.test", isLink: Bool = true, identity: String = "l",
    surroundings: Surroundings = .none, unproven: RiskTarget.Unproven? = nil, inItem: RiskTarget.InItem = .no,
    inDialog: RiskTarget.InDialogOrBar = .no, form: RiskTarget.Form? = nil, role: String = "link", origin: RiskTarget.RoleOrigin = .native, address: String? = nil, title: String? = nil,
    load: String? = "1"
) -> RiskTarget {
    RiskTarget(
        identity: identity, role: role, roleOrigin: origin, takesInsertedText: false, label: label, visibleText: label,
        surroundings: surroundings, inItem: inItem, inDialogOrBar: inDialog, isSecure: false, isDefaultButton: false, submitsForm: false,
        form: form, alsoActs: [], unproven: unproven, site: site, onlyOpensLink: isLink, linkAddress: address, linkTitle: title, pageLoad: load
    )
}

/// The person is asked once for each window and site whether the agent may follow links there.
@Suite struct LinkTests {
    private static func harness(
        _ page: Page, _ gate: RecordingGate = RecordingGate()
    ) throws -> (Harness, FakeBackend) {
        let backend = FakeBackend(.cdp)
        return (try Harness([backend], classifier: ElementRiskClassifier(resolver: page), gate: gate), backend)
    }

    private static let asked = ConfirmationReason.followLinks(site: "https://a.test")

    @Test func oneAnswerCoversTheLinksOfTheSite() async throws {
        let page = Page(link()), gate = RecordingGate(), (h, backend) = try Self.harness(page, gate), seat = try await h.seat()
        let links = [
            link("World news"), link("Sports"), link("Home"), link("Green tea", title: "Green tea, a drink"),
            link("Green tea", surroundings: Surroundings(["Delete all orders?"]), inItem: .yes), link("예능", inItem: .yes, address: "/news/2"),
        ]
        for link in links {
            page.show(link)
            #expect(try await h.perform(click, seat).backend == .cdp)
        }
        #expect(gate.reasons == [Self.asked] && backend.performCount == links.count)
    }

    /// Everything else asks every time, before and after an answer about links.
    @Test(arguments: [
        link("Delete account"), link("Log out", unproven: .otherAddress), link(isLink: false), link(site: nil), link(load: nil), link("Subscribe"),
        link("Cancel"), link("Cancel", inItem: .yes), link("취소", inItem: .yes), link("Close", inItem: .yes), link("Yes", inDialog: .yes), link(inItem: .unknown),
        link("Cancel", surroundings: Surroundings(["Order 5"]), inItem: .yes, address: "/orders/5"), link("Yes", inItem: .yes), link("OK!"), link("확인", inItem: .yes),
        link("Log out", inItem: .yes), link("Cancel booking", inItem: .yes), link("예약 취소", inItem: .yes), link("로그아웃"), link("Home", inItem: .yes),
        link("World news", inItem: .yes, inDialog: .yes), link("World news", inItem: .yes, role: "button", origin: .page),
        link("World news", inItem: .yes, title: "Delete this order"), link("Home", title: "로그아웃"), link(inItem: .yes, address: "/orders/5/cancel"),
        link("Continue", form: .init(asksPassword: false, asksPayment: true, defaultButtonLabel: nil)), link("Stop server", role: "button", origin: .page),
        link(inDialog: .unknown), link(origin: .page),
    ])
    func theAnswerCoversNothingElse(other: RiskTarget) async throws {
        let page = Page(link()), gate = RecordingGate(), (h, _) = try Self.harness(page, gate), seat = try await h.seat()
        _ = try await h.perform(click, seat)
        page.show(other)
        for _ in 0..<2 { _ = try await h.perform(click, seat) }
        #expect(gate.reasons.count == 3 && !gate.reasons.dropFirst().contains(Self.asked))
    }

    /// The address says what opening it does, whatever the link shows, and also behind a harmless name.
    @Test(arguments: ["/logout", "/account/delete?id=1", "/orders/1/cancel", "/a?action=remove", "/log-out", "/signOut", "/x#/unsubscribe", "/%64elete", "/%zz", "/주문/취소/삭제", "/users/log/out"])
    func aRiskyAddressAsksEachTime(address: String) async throws {
        for name in ["World news", "Home"] {
            let page = Page(link()), gate = RecordingGate(), (h, _) = try Self.harness(page, gate), seat = try await h.seat()
            _ = try await h.perform(click, seat)
            page.show(link(name, address: address))
            for _ in 0..<2 { _ = try await h.perform(click, seat) }
            #expect(gate.reasons == [Self.asked, .risk(.risky), .risk(.risky)], "\(name)")
        }
    }

    @Test(arguments: ["/news/2026/12/25", "/wiki/Tea?lang=en#History", "/catalog", "/", "/뉴스/정치"])
    func anOrdinaryAddressDoesNot(address: String) async throws {
        let gate = RecordingGate(), (h, _) = try Self.harness(Page(link(address: address)), gate), seat = try await h.seat()
        for _ in 0..<2 { _ = try await h.perform(click, seat) }
        #expect(gate.reasons == [Self.asked])
    }

    @Test func whatTheAgentCallsRiskyAsks() async throws {
        let gate = RecordingGate(), (h, _) = try Self.harness(Page(link()), gate), seat = try await h.seat()
        _ = try await h.perform(click, seat)
        _ = try await h.perform(click, seat, risk: .risky)
        #expect(gate.reasons == [Self.asked, .risk(.risky)])
    }

    @Test func aRefusalIsNoAnswerForTheNextLink() async throws {
        let gate = RecordingGate(.denied), (h, backend) = try Self.harness(Page(link()), gate), seat = try await h.seat()
        for _ in 0..<2 { #expect(try await h.perform(click, seat).outcome == .denied(Self.asked)) }
        #expect(gate.reasons.count == 2 && backend.performCount == 0)
    }

    /// Also when it went to another page and back between two actions, or loaded again. Without a load nobody is asked once.
    @Test func theAnswerEndsWithThePageLoad() async throws {
        let page = Page(link()), gate = RecordingGate(), (h, _) = try Self.harness(page, gate), seat = try await h.seat()
        _ = try await h.perform(click, seat)
        for load in ["2", "2", "1"] {
            page.show(link(load: load))
            _ = try await h.perform(click, seat)
        }
        #expect(gate.reasons == [Self.asked, Self.asked, Self.asked])
        page.show(link(load: nil))
        for _ in 0..<2 { _ = try await h.perform(click, seat) }
        #expect(gate.reasons.count == 5 && !gate.reasons.suffix(2).contains(Self.asked))
    }

    @Test func theAnswerEndsWithAStop() async throws {
        let gate = RecordingGate(), (h, _) = try Self.harness(Page(link()), gate), seat = try await h.seat()
        _ = try await h.perform(click, seat)
        try await h.stop()
        try await h.resume()
        _ = try await h.perform(click, seat)
        #expect(gate.reasons == [Self.asked, Self.asked])
    }

    @Test func theAnswerEndsWithTheLease() async throws {
        let gate = RecordingGate(), (h, _) = try Self.harness(Page(link()), gate), seat = try await h.seat()
        _ = try await h.perform(click, seat)
        try await h.lease(Fixture.otherAgentWindow, for: seat)
        try await h.lease(Fixture.agentWindow, for: seat)
        _ = try await h.perform(click, seat)
        #expect(gate.reasons == [Self.asked, Self.asked])
    }

    @Test func textsThatCannotBeReadAreRefusedAsBefore() async throws {
        let gate = RecordingGate(), page = Page(link()), (h, _) = try Self.harness(page, gate), seat = try await h.seat()
        _ = try await h.perform(click, seat)
        for inItem in [RiskTarget.InItem.no, .yes] {
            page.show(link(surroundings: .unknown, inItem: inItem))
            #expect(try await h.perform(click, seat).outcome == .refused(.surroundingsUnknown))
        }
    }
}
