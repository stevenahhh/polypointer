import AXDriver
import CoreGraphics
import MCPHost
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine

/// Reads any window through accessibility, so it comes last among the readers.
struct AccessibilityReader: WindowReader {
    let driver: AccessibilityDriver

    func reads(_ window: WindowRef) -> Bool { true }

    func elements(of window: WindowRef) async throws(PerceptionError) -> (all: [ObservedElement], blockedBy: WindowBlocker?) {
        do throws(AXPerceptionError) {
            let content = try await driver.observe(window)
            let elements = content.elements.map { element in
                ObservedElement(
                    ref: element.ref, role: element.role, label: element.label, value: element.value,
                    frame: element.frame.map(WindowFrame.init), isNameUnanswered: element.isNameUnanswered
                )
            }
            return (elements, content.blockedBy)
        } catch {
            throw PerceptionError(error)
        }
    }

    func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation {
        do throws(AXPerceptionError) { return try await driver.waitFor(condition, in: window) } catch { throw PerceptionError(error) }
    }

    func facts(about target: Target?, in window: WindowRef) async -> TargetAnswer {
        do throws(AXPerceptionError) {
            return .known(TargetFacts(try await driver.signals(for: target, in: window)))
        } catch {
            return switch error {
            case .indistinctElement: .indistinct
            case .windowTooLarge: .tooLarge
            case .ambiguousWindow: .ambiguousWindow
            case .tabNotSelected: .tabNotSelected
            case .tabBar: .tabBar
            case .permissionMissing, .windowGone, .windowOnOtherSpace, .staleElement, .notReadable: .unknown
            }
        }
    }
}

extension TargetFacts {
    /// Accessibility never says who chose the role or which scripts hear a click.
    init(_ signals: TargetSignals) {
        self.init(
            identity: signals.identity, role: signals.role, takesInsertedText: signals.takesInsertedText, label: signals.label,
            visibleText: signals.visibleText, surroundings: signals.surroundings,
            surroundingsWithValues: signals.surroundingsWithValues, inItem: signals.isInListItem,
            inDialogOrBar: signals.isInDialogOrBar, isSecure: signals.isSecure, isDefaultButton: signals.isDefaultButton
        )
        setForm(isInWebContent: signals.isInWebContent, asksPassword: signals.asksPassword, defaultButtonLabel: signals.defaultButtonLabel)
    }
}

extension WindowFrame {
    init(_ frame: CGRect) {
        self.init(origin: WindowPoint(x: frame.minX, y: frame.minY), width: frame.width, height: frame.height)
    }
}

extension PerceptionError {
    init(_ error: AXPerceptionError) {
        self = switch error {
        case .permissionMissing: .permissionMissing
        case .windowGone: .windowGone
        case .windowOnOtherSpace: .windowOnOtherSpace
        case .ambiguousWindow: .ambiguousWindow
        case .staleElement: .staleElement
        case .indistinctElement: .indistinctElement
        case .windowTooLarge: .windowTooLarge
        // The server asks about the tab itself after every read, and a read of the window never names the tab bar.
        case .notReadable, .tabNotSelected, .tabBar: .notReadable
        }
    }
}
