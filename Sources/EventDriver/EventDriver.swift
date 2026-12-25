import CoreGraphics
import GuardKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import SystemKit

/// Clicks and scrolls by events into the process of the leased window, only while the person uses another app.
///
/// An app does not say whether a view takes a click while the app is in the background, so a click without a seen
/// effect is uncertain and is never repeated. A click makes its window the main one of its app.
public final class EventDriver: InputBackend {
    public let kind = BackendKind.processEvents
    /// Points of one line, as the events say it.
    private static let line = 10.0
    /// What was measured at once.
    private static let linesAtOnce = 3
    private static let settleTime = Duration.seconds(1)
    /// An app can come to the front a moment after the click did what it should.
    private static let watchTime = Duration.milliseconds(300)
    /// How long before the event the person can have begun a switch that shows only after it.
    private static let switchTime = Duration.milliseconds(500)

    private let permission: EventPermission
    private let targets: any EventTargets
    private let desk: any EventDesk
    private let verify: VerifyOnlyGuard
    private let clock: any EngineClock
    private let flights = Flights()
    private let trail: EventTrail?
    public let memory = EventMemory()

    /// `tag` marks the events of this app, `holds` is its watchdog.
    public convenience init(
        permission: EventPermission, targets: any EventTargets, services: SystemServices, holds: any HoldReporting, tag: Int64,
        clock: any EngineClock, trail: EventTrail? = nil
    ) {
        self.init(
            permission: permission, targets: targets, desk: LiveEventDesk(services: services),
            verify: VerifyOnlyGuard(tag: tag, holds: holds, clock: clock), clock: clock, trail: trail
        )
    }

    init(
        permission: EventPermission, targets: any EventTargets, desk: any EventDesk, verify: VerifyOnlyGuard, clock: any EngineClock,
        trail: EventTrail? = nil
    ) {
        self.trail = trail
        (self.permission, self.targets, self.desk) = (permission, targets, desk)
        (self.verify, self.clock) = (verify, clock)
    }

    public func offer(_ intent: Intent, context: OfferContext) -> Offer? {
        guard context.proximity == .otherApp, let request = Request(intent) else { return nil }
        switch request.act {
        case .click: return permission.clicks && verify.canClick ? Offer() : nil
        case .scroll: return permission.scrolls ? Offer() : nil
        }
    }

    public func releaseAll(seat: SeatID) async { await flights.dropAndWait(for: seat) }

    public func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        guard permit.guardPlan == .verifyOnly, let request = Request(intent), permission.allows(request.act) else {
            throw .notDispatched(.unsupported)
        }
        let first = try await targets.look(
            at: request.target, in: permit.window, toClick: request.act == .click, expect: request.expect,
            mustBeUnchanged: permit.textsMustBeUnchanged, until: permit.deadline
        )
        trail?.reach(.seeWindow)
        let (_, place, start) = try see(permit.window)
        let view = EventMemory.View(window: permit.window, identity: first.identity)
        if case .click = request.act, memory.ignoresClicks(view) { throw .notDispatched(.ignoresBackgroundClicks) }

        let flight = flights.start(for: permit.seat)
        defer { flights.finish(flight, for: permit.seat) }
        let last: any EventLook, before: EventScene
        switch request.act {
        case .click:
            let spot = WindowSpot(window: permit.window, start: start, point: first.point)
            trail?.reach(.startWatch)
            let prepared = try await verify.prepareClick(at: spot, permit)
            guard flight.onStop(forget: prepared.forget, hurry: prepared.hurry) else { throw .stopped }
            let stopWatch = permit.stopCheck.whenStopped {
                flight.drop()
                flight.tellWatchdog()
            }
            defer { stopWatch.end() }
            last = try await first.again(until: permit.deadline)
            trail?.reach(.seeWindow)
            before = try see(permit.window).scene
            trail?.reach(.ticket)
            let ticket = try verify.authorize(permit, texts: last.texts, toPress: true, lookedAt: last.textsReadAt)
            guard flight.beginPosting() else { throw .stopped }
            trail?.reach(.post)
            try verify.click(prepared, ticket)
        case .scroll(let lines):
            last = try await first.again(until: permit.deadline)
            trail?.reach(.seeWindow)
            before = try see(permit.window).scene
            trail?.reach(.ticket)
            let spot = WindowSpot(window: permit.window, start: start, point: first.point)
            try scroll(lines, at: spot, permit, last, flight)
        }
        trail?.reach(.posted)
        // The button is up, so a release has nothing to wait for.
        flights.finish(flight, for: permit.seat)
        let posted = clock.now, watched = posted + Self.watchTime
        // Nothing below may say that nothing was dispatched, or another backend would do it again.
        let proof = await last.effect(until: min(clock.now + Self.settleTime, permit.deadline))
        try? await clock.sleep(until: watched)
        let passed = clock.now.sinceOrigin - posted.sinceOrigin
        let after = desk.scene(since: before.focus.mark), pid = permit.window.pid
        let person = desk.person(within: passed + Self.switchTime)
        let disturbed = before.disturbances(until: after, by: pid)
        let pause = before.pause(
            until: after, by: permit.window, person, isFrontAppRunning: before.frontApp.map(desk.isRunning) ?? true)
        if let pause { memory.pause(EventPause(app: place.app, appName: place.appName, change: pause.change, cause: pause.cause)) }
        if case .click = request.act { memory.note(view, wasIgnored: proof.isUnverified && disturbed.isEmpty) }
        guard !disturbed.isEmpty else { return Delivery(proof: proof, guardReport: .clean) }
        return Delivery(
            proof: proof.adding("the app in front or the order of the windows changed at that time" + (pause?.cause == .click ? "" : ", perhaps by the person")),
            guardReport: .violated(disturbed))
    }

    /// Directly before the event once more, because the looks can take seconds in which the person changes something
    /// themselves, or another agent disturbs them with the same app.
    private func see(_ window: WindowRef) throws(ActionError) -> (scene: EventScene, place: EventScene.Place, start: ProcessStart) {
        guard let scene = desk.scene(since: nil), scene.frontApp != nil else { throw .notDispatched(.humanPresent) }
        guard let place = scene.place(of: window) else { throw .notDispatched(.staleElement) }
        guard place.isOnScreen, let start = place.start else { throw .notDispatched(.unsupported) }
        guard !memory.isPaused(place.app) else { throw .notDispatched(.clicksDisturbedPerson) }
        return (scene, place, start)
    }

    private func scroll(
        _ lines: Int, at spot: WindowSpot, _ permit: borrowing ActionPermit, _ look: any EventLook, _ flight: Flight
    ) throws(ActionError) {
        guard flight.beginPosting() else { throw .stopped }
        var left = lines
        while left > 0 {
            let step = min(left, Self.linesAtOnce)
            do throws(ActionError) {
                // What was looked at moves with the first step, so the time of that look says nothing about the others.
                let ticket = try verify.authorize(
                    permit, texts: look.texts, toPress: false, lookedAt: left == lines ? look.textsReadAt : clock.now)
                // Down is negative in an event.
                try verify.scroll(lines: -step, at: spot, ticket)
            } catch {
                guard left < lines, case .notDispatched = error else { throw error }
                throw .dispatchedUnverified(Observation("only a part of the way was scrolled"))
            }
            left -= step
        }
    }

    enum Act: Equatable { case click, scroll(lines: Int) }

    /// An intent this backend can carry out, taken apart.
    private struct Request {
        let act: Act
        let target: Target
        var expect: Condition?

        init?(_ intent: Intent) {
            switch intent {
            case .click(let target, let expect): (act, self.target, self.expect) = (.click, target, expect)
            // Only this direction was measured, and only whole lines.
            case .scroll(let target, 0, let dy) where dy >= EventDriver.line && dy.isFinite && dy < 100_000:
                (act, self.target) = (.scroll(lines: Int(dy / EventDriver.line)), target)
            default: return nil
            }
        }
    }
}

private extension Proof {
    func adding(_ text: String) -> Proof {
        switch self {
        case .verified(let seen): .verified(Observation(seen.summary + "; " + text))
        case .unverified(let seen): .unverified(Observation(seen.summary + "; " + text))
        }
    }

    var isUnverified: Bool { if case .unverified = self { true } else { false } }
}

/// What the driver has to know about a control. The app fills it, because drivers do not know each other.
public protocol EventTargets: Sendable {
    /// Throws unless the control at the target is the one that was judged, and may be clicked in this window. One that
    /// opens a menu may never be: the menu could come up over the windows of the person. With `mustBeUnchanged` the texts
    /// around the control are compared with those that were judged, in this look and in the last one.
    func look(
        at target: Target, in window: WindowRef, toClick: Bool, expect: Condition?, mustBeUnchanged: Bool, until deadline: Moment
    ) async throws(ActionError) -> any EventLook
}

public protocol EventLook: Sendable {
    /// Stays the same as long as the control and the texts around it do.
    var identity: String { get }
    /// From the upper left corner of the window.
    var point: CGPoint { get }
    /// What this look did about the texts around the control, and not what it was asked to do.
    var texts: TextsLook { get }
    /// When it had compared those texts. When it ended, if it compared none.
    var textsReadAt: Moment { get }
    /// Directly before the event. Throws when the control, its place or the texts around it changed.
    func again(until deadline: Moment) async throws(ActionError) -> any EventLook
    /// Whether the event did something, by the rules of the contract.
    func effect(until deadline: Moment) async -> Proof
}

/// Whether events may be sent at all. Nothing else switches them on.
public struct EventPermission: Sendable {
    /// Without it nobody knows that a view gets the release of a click when this app dies in between. True only after
    /// a screen run has shown a release into another process.
    private static let isReleaseIntoProcessShown = false

    public let clicks: Bool
    let scrolls: Bool

    /// `report` holds only what was measured on the running build of macOS.
    public init(report: CapabilityReport) { self.init(report: report, isReleaseShown: Self.isReleaseIntoProcessShown) }

    /// Only for `ProbeDriver events`, which measures the driver before anything may switch it on. A test looks into the
    /// built files of the app for any use of it.
    @_spi(EventCase) public init(clicks: Bool, scrolls: Bool) { (self.clicks, self.scrolls) = (clicks, scrolls) }

    init(report: CapabilityReport, isReleaseShown: Bool) {
        let gate = report[.otherAppFirstMouseClick]
        clicks = isReleaseShown && gate.verdict == .go && ["click", "repeatClick", "clickPlaces"].allSatisfy { gate.sub($0) == .go }
        scrolls = clicks && gate.sub("scroll") == .go
    }

    fileprivate func allows(_ act: EventDriver.Act) -> Bool { act == .click ? clicks : scrolls }
}

/// One action from its first look to its last event.
final class Flight: Sendable {
    private struct State {
        var isDropped = false
        var isPosting = false
        var forget: (@Sendable () -> Void)?
        var hurry: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    /// What the watchdog is told when this ends early. False when it was dropped before.
    func onStop(forget: @escaping @Sendable () -> Void, hurry: @escaping @Sendable () -> Void) -> Bool {
        state.withLock { state in
            (state.forget, state.hurry) = (forget, hurry)
            return !state.isDropped
        }
    }

    /// False when it was dropped and must not post.
    func beginPosting() -> Bool {
        state.withLock { state in
            state.isPosting = !state.isDropped
            return state.isPosting
        }
    }

    /// True when it has posted nothing and never will.
    @discardableResult func drop() -> Bool {
        state.withLock { state in
            state.isDropped = !state.isPosting
            return state.isDropped
        }
    }

    /// After `drop`. Waits for nothing.
    func tellWatchdog() { state.withLock { $0.isDropped ? $0.forget : $0.hurry }?() }
}

/// The actions that a release has to wait for. The engine bounds the wait.
final class Flights: Sendable {
    private struct State {
        var running: [SeatID: Flight] = [:]
        var waiting: [SeatID: [CheckedContinuation<Void, Never>]] = [:]
    }

    private let state = Mutex(State())

    /// The engine runs one action of a seat at a time.
    func start(for seat: SeatID) -> Flight {
        let flight = Flight()
        state.withLock { $0.running[seat] = flight }
        return flight
    }

    func finish(_ flight: Flight, for seat: SeatID) {
        let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard state.running[seat] === flight else { return [] }
            state.running[seat] = nil
            return state.waiting.removeValue(forKey: seat) ?? []
        }
        for continuation in waiting { continuation.resume() }
    }

    func dropAndWait(for seat: SeatID) async {
        await withCheckedContinuation { continuation in
            let (flight, isWaiting) = state.withLock { state -> (Flight?, Bool) in
                guard let flight = state.running[seat] else { return (nil, false) }
                guard !flight.drop() else { return (flight, false) }
                state.waiting[seat, default: []].append(continuation)
                return (flight, true)
            }
            flight?.tellWatchdog()
            if !isWaiting { continuation.resume() }
        }
    }
}
