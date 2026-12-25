import CDPDriver
import MCPHost
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine

/// Reads the web page in a window of a browser that the driver is connected to.
struct BrowserReader: WindowReader {
    let driver: BrowserDriver

    func reads(_ window: WindowRef) -> Bool { driver.drives(window) }

    func elements(of window: WindowRef) async throws(PerceptionError) -> (all: [ObservedElement], blockedBy: WindowBlocker?) {
        do throws(PageReadError) {
            let elements = try await driver.observe(window).elements.map { element in
                ObservedElement(
                    ref: element.ref, role: element.role, label: element.label, value: element.value,
                    frame: element.frame.map(WindowFrame.init)
                )
            }
            return (elements, nil)
        } catch {
            throw PerceptionError(error)
        }
    }

    func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation {
        do throws(PageReadError) { return try await driver.waitFor(condition, in: window) } catch { throw PerceptionError(error) }
    }

    func facts(about target: Target?, in window: WindowRef) async -> TargetAnswer {
        if let signals = await driver.signals(for: target, in: window) { return .known(TargetFacts(signals)) }
        guard let target, await !driver.obstacles(to: target, in: window).isEmpty else { return .unknown }
        return .obstructed
    }
}

extension TargetFacts {
    init(_ signals: ElementSignals) {
        let isText = signals.role == "textfield"
        self.init(
            identity: signals.identity, role: signals.role, roleOrigin: RiskTarget.RoleOrigin(signals.roleOrigin),
            // A click into a field only gives it the focus, so no script hears one. Nothing else says it.
            clickHandlers: isText ? RiskTarget.ClickHandlers.none : .unknown, takesInsertedText: isText && !signals.isSecure,
            label: signals.label, visibleText: signals.visibleText, surroundings: signals.surroundings,
            surroundingsWithValues: signals.surroundingsWithValues,
            inItem: signals.inItem == .unknown ? nil : signals.inItem == .yes,
            inDialogOrBar: signals.inDialogOrBar == .unknown ? nil : signals.inDialogOrBar == .yes,
            isSecure: signals.isSecure, mayBeSecret: signals.mayBeSecret, isDefaultButton: signals.isDefaultButton,
            submitsForm: signals.submitsForm,
            form: signals.form.map { form in
                .known(
                    posts: form.posts, asksPassword: form.asksPassword, asksPayment: form.asksPayment,
                    defaultButtonLabel: form.defaultButtonLabel, opensAddress: form.opensAddress
                )
            } ?? .none,
            alsoActs: signals.unproven == nil ? [] : nil, unproven: signals.unproven.map(RiskTarget.Unproven.init), site: signals.site,
            onlyOpensLink: signals.onlyOpensLink
        )
    }
}

extension RiskTarget.RoleOrigin {
    init(_ origin: ElementSignals.RoleOrigin) {
        self = switch origin {
        case .native: .native
        case .page: .page
        case .unknown: .unknown
        }
    }
}

extension RiskTarget.Unproven {
    init(_ reason: ElementSignals.Unproven) {
        self = switch reason {
        case .otherParts: .otherParts
        case .notReadable: .notReadable
        case .otherAddress: .otherAddress
        case .otherFocus: .otherFocus
        }
    }
}

extension PerceptionError {
    init(_ error: PageReadError) {
        self = switch error {
        case .windowGone: .windowGone
        case .ambiguousWindow: .ambiguousWindow
        case .staleElement: .staleElement
        case .notReadable: .notReadable
        }
    }
}
