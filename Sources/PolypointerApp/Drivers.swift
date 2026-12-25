import AXDriver
import EventDriver
import Foundation
import GuardKit
import MCPHost
import OverlayUI
import SeatCore
import SeatEngine
import Synchronization
import SystemKit

/// The code that reads and operates windows. A driver is added here and nowhere else. Until then its
/// place stays empty: the engine refuses what no backend offers, and reading elements fails.
struct Drivers: Sendable {
    var backends: [any InputBackend] = []
    /// The first one that reads a window is asked about it.
    var readers: [any WindowReader] = []
    var guardPolicy: any GuardPolicy = VerifyOnlyGuardPolicy()
    /// Hears of every window that an agent gave up or lost, once every release of its input has returned.
    var windowVacated: @Sendable (WindowRef) -> Void = { _ in }
    var browser: AgentBrowser?
    /// Which apps get no more clicks, why, and the way to allow them again. Nil while clicks by events are off.
    var eventMemory: EventMemory?
    /// The gated features whose code is part of this build.
    var gated: Set<Gate> = []

    /// The browser driver adds its own. Drivers that read or watch use the services and the clock of the engine. Whether events
    /// are sent comes from `report` and from nothing else.
    static func included(
        services: SystemServices, clock: any EngineClock, report: CapabilityReport = .bundled(),
        startWatchdog: (_ tag: Int64) -> (any HoldReporting)? = { startOwnWatchdog($0) }
    ) -> Drivers {
        let accessibility = AccessibilityDriver(services: services, clock: clock)
        var drivers = Drivers(backends: [accessibility], readers: [AccessibilityReader(driver: accessibility)])
        drivers.addEvents(
            EventPermission(report: report), accessibility, services: services, clock: clock, startWatchdog: startWatchdog)
        return drivers
    }

    /// Only if `permission` allows it and a watchdog runs that would let go of a button if this app died.
    mutating func addEvents(
        _ permission: EventPermission, _ accessibility: AccessibilityDriver, services: SystemServices, clock: any EngineClock,
        startWatchdog: (_ tag: Int64) -> (any HoldReporting)?
    ) {
        let tag = Int64.random(in: 1...Int64.max)
        guard permission.clicks, let watchdog = startWatchdog(tag) else { return }
        let driver = EventDriver(
            permission: permission, targets: AccessibilityEventTargets(driver: accessibility), services: services, holds: watchdog,
            tag: tag, clock: clock
        )
        backends.append(driver)
        eventMemory = driver.memory
        gated.insert(.otherAppFirstMouseClick)
    }

    private static func startOwnWatchdog(_ tag: Int64) -> (any HoldReporting)? {
        let program = Bundle.main.bundleURL.appending(path: "Contents/Helpers/FocusWatchdog")
        return try? WatchdogLink.start(program, tag: tag, clock: SystemEngineClock())
    }

    func reader(of window: WindowRef) -> (any WindowReader)? { readers.first { $0.reads(window) } }
}

extension PausedApp {
    init(_ pause: EventPause) {
        let change: Change = switch pause.change {
        case .appCameForward: .appCameForward
        case .otherAppCameForward: .otherAppCameForward
        case .windowCameForward: .windowCameForward
        case .notKnown: .notKnown
        }
        self.init(identifier: pause.app, name: pause.appName, change: change, mayBePerson: pause.cause == .personOrClick)
    }
}

/// What the app needs from a driver besides acting.
protocol WindowReader: Sendable {
    func reads(_ window: WindowRef) -> Bool
    /// With what keeps the window from being used, as far as that is known.
    func elements(of window: WindowRef) async throws(PerceptionError) -> (all: [ObservedElement], blockedBy: WindowBlocker?)
    func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation
    /// The focused element when `target` is nil.
    func facts(about target: Target?, in window: WindowRef) async -> TargetAnswer
}

enum TargetAnswer: Sendable {
    case known(TargetFacts)
    case unknown
    /// Nothing tells the element apart from others, however often it is observed.
    case indistinct
    /// A press would set off another control, or more than one. A driver that is not sure says `unknown`.
    case obstructed
    /// The window has too many elements to be read in time.
    case tooLarge
    /// The window cannot be told apart from another one of its app.
    case ambiguousWindow
    /// The window is a tab that is not selected.
    case tabNotSelected
    /// The element is in the tab bar of the window.
    case tabBar
}

/// What a driver found out about a target. Nil always means "not known".
struct TargetFacts: Sendable {
    enum Form: Sendable {
        case none, unknown
        case known(asksPassword: Bool?, asksPayment: Bool?, defaultButtonLabel: String?, opensAddress: Bool? = nil)
    }

    var identity: String
    var role: String
    var roleOrigin: RiskTarget.RoleOrigin?
    var takesInsertedText: Bool?
    var label: String?
    var visibleText: String?
    var surroundings = Surroundings.unknown
    /// Nil when no value of a field was left out of `surroundings`.
    var surroundingsWithValues: Surroundings?
    /// Whether it belongs to an item of a list.
    var inItem: Bool?
    /// Whether it stands in a dialog, sheet, popover or toolbar, or closes the window.
    var inDialogOrBar: Bool?
    var isSecure: Bool?
    /// True only from a driver that looked at the words of the field.
    var mayBeSecret = false
    var isDefaultButton: Bool?
    var submitsForm: Bool?
    var form = Form.unknown
    /// The other controls that the same press sets off, all of them; empty only when the driver looked.
    var alsoActs: [TargetFacts]?
    /// Only from a driver that works by proof.
    var unproven: RiskTarget.Unproven?
    var site: String?
    var onlyOpensLink = false
    var linkAddress: String?
    var linkTitle: String?
    var pageLoad: String?
}

extension TargetFacts {
    /// For a driver that reads through accessibility, which does not know forms. Outside of web content a
    /// control sends no form. `isInWebContent` may be false only when every element from the window to the
    /// target was read; nil leaves everything open, as in web content. A password that the dialog asks for
    /// counts in any case, and the default button is named in the prompt for Return.
    ///
    /// The driver presses or selects the target itself, not a place, so outside of web content it reaches no other
    /// control. Inside, a press can go on to what is around it, which accessibility does not tell.
    mutating func setForm(isInWebContent: Bool?, asksPassword: Bool?, defaultButtonLabel: String?) {
        let isNative = isInWebContent == false
        submitsForm = isNative ? false : nil
        alsoActs = isNative ? [] : nil
        form = isNative && asksPassword == false && defaultButtonLabel == nil ? .none : .known(
            asksPassword: asksPassword, asksPayment: isNative ? false : nil, defaultButtonLabel: defaultButtonLabel
        )
    }
}

extension RiskTarget {
    /// Whatever is not known takes the value that makes the action riskier.
    init(_ facts: TargetFacts) {
        let form: Form? = switch facts.form {
        case .none: nil
        case .unknown: Form(asksPassword: true, asksPayment: true, defaultButtonLabel: nil)
        case .known(let password, let payment, let button, let opensAddress):
            Form(asksPassword: password ?? true, asksPayment: payment ?? true, defaultButtonLabel: button, opensAddress: opensAddress ?? false)
        }
        self.init(
            identity: facts.identity, role: facts.role, roleOrigin: facts.roleOrigin ?? .page,
            takesInsertedText: facts.takesInsertedText ?? false,
            label: facts.label, visibleText: facts.visibleText, surroundings: facts.surroundings,
            inItem: facts.inItem.map { $0 ? .yes : .no } ?? .unknown,
            inDialogOrBar: facts.inDialogOrBar.map { $0 ? .yes : .no } ?? .unknown,
            isSecure: facts.isSecure ?? true, isDefaultButton: facts.isDefaultButton ?? true, submitsForm: facts.submitsForm ?? true,
            form: form, alsoActs: facts.alsoActs?.map { RiskTarget($0) }, unproven: facts.unproven,
            mayBeSecret: facts.mayBeSecret, surroundingsWithValues: facts.surroundingsWithValues,
            site: facts.site, onlyOpensLink: facts.onlyOpensLink, linkAddress: facts.linkAddress, linkTitle: facts.linkTitle, pageLoad: facts.pageLoad
        )
    }
}

/// Asks the driver of a window about the targets of one action, once for each, and keeps why the action
/// cannot be about them.
private final class AskedTargets: RiskTargetResolving {
    private let reader: (any WindowReader)?
    private let found = Mutex<Refusal?>(nil)

    init(_ reader: (any WindowReader)?) { self.reader = reader }

    /// Why the action cannot be about its target.
    var refusal: Refusal? { found.withLock { $0 } }

    func resolve(_ target: Target?, in window: WindowRef) async -> RiskTarget? {
        switch await reader?.facts(about: target, in: window) {
        case .known(let facts)?: return RiskTarget(facts)
        case .indistinct?: found.withLock { $0 = .indistinctElement }
        case .obstructed?: found.withLock { $0 = $0 ?? .otherControl }
        case .tooLarge?: found.withLock { $0 = $0 ?? .windowTooLarge }
        case .ambiguousWindow?: found.withLock { $0 = $0 ?? .ambiguousWindow }
        case .tabNotSelected?: found.withLock { $0 = $0 ?? .tabNotSelected }
        case .tabBar?: found.withLock { $0 = $0 ?? .tabBar }
        case .unknown?, nil: break
        }
        return nil
    }
}

/// Rates an action by its targets, and refuses it when nothing tells one of them apart from others or when
/// it would reach another control.
struct TargetClassifier: RiskClassifier {
    let drivers: Drivers

    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        await classify(intent, context: context, by: nil)
    }

    func classify(_ intent: Intent, context: OfferContext, by backend: BackendKind?) async -> RiskAssessment {
        let targets = AskedTargets(drivers.reader(of: context.window))
        let rating = await ElementRiskClassifier(resolver: targets).classify(intent, context: context, by: backend)
        // Moving the pointer or scrolling there presses nothing.
        if let refusal = targets.refusal, refusal == .indistinctElement || rating.level > .safe {
            return RiskAssessment(level: .risky, refusal: refusal)
        }
        return rating
    }
}
