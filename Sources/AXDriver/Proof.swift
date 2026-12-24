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

        case .look(let before):
            guard case .look(let windowBefore, let elementBefore, let expectFailed) = before else {
                preconditionFailure("a click was prepared without a look at the window")
            }
            guard let expect else {
                guard let change = try change(after: acted, windowBefore, elementBefore, in: window) else {
                    return .nothing("no change was seen")
                }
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
            guard let change = try change(after: acted, windowBefore, elementBefore, in: window) else {
                return .nothing("the expected condition was not met by the action, and no change was seen")
            }
            return .otherChange(change + ", but the expected condition was not met by the action")
        }
    }

    /// Only what was read counts; an error is no change. When the app refused the action, a change
    /// elsewhere in the window is no sign of its effect.
    private func change(
        after acted: Acted, _ windowBefore: [NodeContent]?, _ elementBefore: NodeContent?, in window: WindowRef
    ) throws -> String? {
        let wasRefused = acted.failure != nil && acted.failure != .cannotComplete
        if let elementBefore, let now = try calls.contentUnlessGone(of: acted.element), now != elementBefore {
            return "the element changed"
        }
        do {
            let now = try readTree(acted.root).comparableContents
            guard let windowBefore, !wasRefused, let now, now != windowBefore else { return nil }
            return "the window changed"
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
