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

        case .unreadable:
            return .hopeless("the scroll position cannot be read")

        case .change(let elementBefore, let vicinityBefore, let openingsBefore, let expectFailed):
            func change() throws -> String? {
                try self.change(after: acted, elementBefore, vicinityBefore, openingsBefore, in: window)
            }
            let seen = Result { try look(for: change, expect: expect, expectFailed, root: acted.root, in: window) }
            // Asked last, because the person can switch the tab while the rest is read.
            guard let shown = try? calls.windows(pid: window.pid) else { return .nothing("the app did not name its windows after the action") }
            // The app does not name a window of another Space; the catalog still finds it by its remembered element.
            var isShown = shown.contains(acted.root)
            if !isShown, case .one(let found)? = try? windows.match(window) { isShown = found.element == acted.root }
            guard !isShown else { return try seen.get() }
            if windows.isListed(window) { return .nothing("the window is not shown any more, maybe because another tab was selected") }
            let closed = "the window closed"
            return expect == nil ? .proven(closed) : .otherChange(closed + ", but the expected condition was not met by the action")
        }
    }

    private func look(
        for change: () throws -> String?, expect: Condition?, _ expectFailed: Bool, root: AXElement, in window: WindowRef
    ) throws -> Look {
        guard let expect else {
            guard let change = try change() else { return .nothing("no change that proves the action was seen; name the text it should lead to in expect") }
            return .proven(change)
        }
        let judged: Judgement
        do {
            judged = try judge(expect, in: window, root: root)
        } catch Problem.stale {
            return .hopeless("the element that limits the expected condition is gone")
        }
        if judged == .holds, expectFailed { return .proven("the expected condition holds") }
        let cannotBeTold = "the expected condition cannot be told, because something in the window could not be read"
        guard let change = try change() else {
            return .nothing(judged == .unknown
                ? cannotBeTold + ", and no change was seen at the element or around it"
                : "the expected condition was not met by the action, and no change was seen at the element or around it")
        }
        return .otherChange(change + (judged == .unknown ? ", but " + cannotBeTold : ", but the expected condition was not met by the action"))
    }

    /// The changes that prove an action without a condition: of the element, of the row or group it is
    /// in, or a window, sheet or menu of the app that opened or closed. A change elsewhere in the
    /// window proves nothing, and neither does a text that changes by itself or only in its numbers, unless
    /// it is the value of the target. Only what was read counts; an error is no change.
    /// When the app refused the action, only the element itself and the end of its window count.
    private func change(
        after acted: Acted, _ element: NodeContent?, _ vicinity: [NodeContent]?, _ openings: Openings?, in window: WindowRef
    ) throws -> String? {
        if let element, let now = try calls.contentUnlessGone(of: acted.element), now.asProof(isTarget: true).differs(from: element.asProof(isTarget: true)) {
            return "the element changed"
        }
        do {
            let opened = try self.openings(of: window, root: acted.root)
            guard acted.failure == nil || acted.failure == .cannotComplete else { return nil }
            if let vicinity, let place = acted.vicinity, let now = try read(place)?.contents, now.differs(from: vicinity) {
                return "what is around the element changed"
            }
            if let openings, let opened, opened != openings { return "a window, sheet or menu opened or closed" }
            return nil
        } catch where error == .invalidElement {
            // It is closing. The next look finds out whether it did.
            return nil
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
