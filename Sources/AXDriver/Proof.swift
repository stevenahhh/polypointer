import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit

extension AccessibilityDriver {
    /// How long an action waits for its effect.
    static let settleTime = Duration.seconds(1)
    private static let lookPace = Duration.milliseconds(50)

    private enum Look: Sendable {
        case proven(String)
        /// Something changed, but not what the caller expects.
        case otherChange(String)
        case nothing(String)
        /// Looking again cannot prove it.
        case hopeless(String)
    }

    /// Looks for the effect now, after each change the app reports and once more at the end.
    func verify(_ acted: Acted, expect: Condition?, window: WindowRef, until deadline: Moment) async -> Proof {
        let end = min(clock.now + Self.settleTime, deadline)
        let timer = Task.detached { [clock] in
            try? await clock.sleep(until: end)
            acted.changes.finish()
        }
        defer { timer.cancel() }
        var isLast = false
        while true {
            let seen = await look(for: acted, expect: expect, window: window, until: deadline)
            switch seen {
            case .proven(let text): return .verified(Observation(text))
            case .hopeless(let text): return .unverified(Observation(text))
            case .otherChange(let text) where isLast: return .verified(Observation(text))
            case .nothing(let text) where isLast:
                let answer = acted.failure.map { "; the app answered the action with error \($0.code)" } ?? ""
                return .unverified(Observation(text + answer))
            case .otherChange, .nothing: break
            }
            if await acted.changes.next() {
                try? await clock.sleep(until: min(clock.now + Self.lookPace, end))
            } else {
                isLast = true
            }
        }
    }

    private func look(for acted: Acted, expect: Condition?, window: WindowRef, until deadline: Moment) async -> Look {
        do {
            return try await lanes.withTurn(for: window.pid, until: deadline) { turn in
                try await turn.call(until: deadline) { [self] in try look(for: acted, expect: expect, window: window) }
            }
        } catch LaneError.notStarted(.processExited), LaneError.abandoned(.processExited) {
            return .hopeless("the app quit")
        } catch {
            return .nothing("the app did not answer after the action")
        }
    }

    private func look(for acted: Acted, expect: Condition?, window: WindowRef) throws -> Look {
        switch acted.effect {
        case .text(let expected, let isNew):
            guard isNew else { return .hopeless("the text was the same before") }
            guard case .text(let now)? = try calls.describe(acted.element).content.value, now.isSameText(as: expected) else {
                return .nothing("the text does not read back as expected")
            }
            return .proven("the text reads back as expected")

        case .position(let before, let forward, let isSteady):
            guard isSteady else { return .hopeless("the content was scrolling by itself") }
            guard let now = try calls.value(of: acted.element)?.number, forward ? now > before : now < before else {
                return .nothing("the scroll position did not change as asked")
            }
            return .proven("the scroll position changed")

        case .change(let elementBefore, let vicinityBefore, let openingsBefore, let expectFailed):
            func change() throws -> String? {
                try self.change(after: acted, elementBefore, vicinityBefore, openingsBefore, in: window)
            }
            guard let expect else {
                guard let change = try change() else { return .nothing("no change was seen at the element or around it") }
                return .proven(change)
            }
            do {
                if try judge(expect, in: window, root: acted.root) == .holds, expectFailed {
                    return .proven("the expected condition holds")
                }
            } catch Problem.stale {
                return .hopeless("the element that limits the expected condition is gone")
            } catch let failure as AXCallFailure where failure == .invalidElement {
                // The window is gone, which `change` reports.
            }
            guard let change = try change() else {
                return .nothing("the expected condition was not met by the action, and no change was seen at the element or around it")
            }
            return .otherChange(change + ", but the expected condition was not met by the action")
        }
    }

    /// The changes that prove an action without a condition: of the element, of the row or group it is
    /// in, or a window, sheet or menu of the app that opened or closed. A change elsewhere in the
    /// window proves nothing, and neither does a text that changes by itself, such as a clock, or the
    /// value of a progress indicator. Only what was read counts; an error is no change.
    /// When the app refused the action, only the element itself and the end of its window count.
    private func change(
        after acted: Acted, _ element: NodeContent?, _ vicinity: Vicinity?, _ openings: Openings?, in window: WindowRef
    ) throws -> String? {
        if let element, let now = try calls.contentUnlessGone(of: acted.element), now.withoutPassingTexts.differs(from: element.withoutPassingTexts) {
            return "the element changed"
        }
        do {
            let outline = TreeOutline(try readTree(acted.root))
            guard acted.failure == nil || acted.failure == .cannotComplete else { return nil }
            if let vicinity, let now = outline.contents(of: vicinity.member, in: vicinity.parent), now.differs(from: vicinity.contents) {
                return "what is around the element changed"
            }
            if let openings, let now = outline.openings(windows: try calls.windows(pid: window.pid)),
               now.isComplete == openings.isComplete, now != openings {
                return "a window, sheet or menu opened or closed"
            }
            return nil
        } catch where error == .invalidElement {
            // Neither the window server nor the app may list it any more. An app that quit does not answer.
            guard case .notFound = try windows.match(window) else { return nil }
            return "the window closed"
        }
    }
}

private extension AccessibilityCalls {
    func contentUnlessGone(of element: AXElement) throws(AXCallFailure) -> NodeContent? {
        do {
            return try describe(element).content
        } catch {
            guard error == .invalidElement else { throw error }
            return nil
        }
    }
}
