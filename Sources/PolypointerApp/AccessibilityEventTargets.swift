import AXDriver
import CoreGraphics
import EventDriver
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.

/// Tells the driver for events what accessibility knows about a target. Drivers do not know each other.
struct AccessibilityEventTargets: EventTargets {
    private struct Look: EventLook {
        let look: AXEventLook
        var identity: String { look.identity }
        var point: CGPoint { look.point }
        var texts: TextsLook { look.texts }
        var textsReadAt: Moment { look.textsReadAt }

        func again(until deadline: Moment) async throws(ActionError) -> any EventLook { Look(look: try await look.again(until: deadline)) }
        func effect(until deadline: Moment) async -> Proof { await look.effect(until: deadline) }
    }

    let driver: AccessibilityDriver

    func look(
        at target: Target, in window: WindowRef, toClick: Bool, expect: Condition?, mustBeUnchanged: Bool, until deadline: Moment
    ) async throws(ActionError) -> any EventLook {
        Look(look: try await driver.look(
            before: toClick ? .click : .scroll, at: target, in: window, expect: expect, mustBeUnchanged: mustBeUnchanged, until: deadline))
    }
}
