import CoreGraphics
@_spi(CaptureProbe) import CaptureDriver

/// Whether the event that a screen case is about really happened. Without it the case is untested,
/// however good the picture is.
enum CaptureRules {
    struct ListedWindow {
        let number: Int
        let pid: Int
        let frame: CGRect
        let alpha: Double

        init?(_ entry: [CFString: Any]) {
            guard let number = entry[kCGWindowNumber] as? Int, let pid = entry[kCGWindowOwnerPID] as? Int,
                  let bounds = entry[kCGWindowBounds] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            (self.number, self.pid, self.frame) = (number, pid, frame)
            alpha = entry[kCGWindowAlpha] as? Double ?? 0
        }
    }

    /// All times are nanoseconds on one clock.
    static func isInside(_ from: UInt64, _ to: UInt64, _ start: UInt64, _ end: UInt64) -> Bool {
        start <= from && from <= to && to <= end
    }

    /// S7: a refusal by a lookup or anything else says nothing about screenRect.
    static func isRefusedByScreenRect(isHit: Bool, _ refusal: CaptureMeasurement.Refusal?) -> Bool {
        isHit && refusal == .screenRect
    }

    /// S9: the lists were read right before and right after one capture.
    static func wasRemoved(_ display: Int, before: Set<Int>, after: Set<Int>) -> Bool {
        before.contains(display) && !after.contains(display)
    }

    /// S9: errors that a display going away can cause. Not busy, for which the system is never asked,
    /// and none that would claim something else, such as a lost lease or grant.
    static func isExplainedByRemoval(_ error: CaptureError?) -> Bool {
        switch error {
        case .geometryUncertain, .notOnScreen, .unavailable: true
        case nil, .permissionMissing, .leaseLost, .borderEmpty, .busy, .overloaded, .deadline, .cancelled: false
        }
    }

    /// S11: a window of the target that was not there before, at least as large as asked for and, unless
    /// it opens beside it, over the captured window.
    static func isShown(
        _ size: CGSize, of pid: Int, over frame: CGRect?, in listed: [ListedWindow], before: Set<Int>
    ) -> Bool {
        listed.contains { window in
            window.pid == pid && !before.contains(window.number) && window.alpha > 0
                && window.frame.width >= size.width && window.frame.height >= size.height
                && (frame.map(window.frame.intersects) ?? true)
        }
    }

    static func isSame(_ a: CGRect, _ b: CGRect) -> Bool {
        [a.minX - b.minX, a.minY - b.minY, a.width - b.width, a.height - b.height].allSatisfy { abs($0) < 0.5 }
    }

    /// Part of `ProbeDriver capture --self-check`.
    static func selfCheck() -> Bool {
        func listed(_ number: Int, _ pid: Int, _ frame: CGRect, alpha: Double = 1) -> [CFString: Any] {
            [
                kCGWindowNumber: number, kCGWindowOwnerPID: pid, kCGWindowAlpha: alpha,
                kCGWindowBounds: ["X": frame.minX, "Y": frame.minY, "Width": frame.width, "Height": frame.height],
            ]
        }
        let (b, sheet) = (CGRect(x: 200, y: 160, width: 480, height: 400), CGRect(x: 120, y: 190, width: 640, height: 520))
        func isSheetShown(_ entry: [CFString: Any], before: Set<Int> = [1]) -> Bool {
            isShown(sheet.size, of: 10, over: b, in: [entry].compactMap(ListedWindow.init), before: before)
        }
        let checks: [(String, Bool)] = [
            ("inside", isInside(5, 6, 5, 6)), ("starts before", !isInside(4, 6, 5, 9)), ("ends after", !isInside(6, 10, 5, 9)),
            ("refused by screenRect", isRefusedByScreenRect(isHit: true, .screenRect)),
            ("refused by a lookup", !isRefusedByScreenRect(isHit: true, .lookup)),
            ("refused without a hit", !isRefusedByScreenRect(isHit: false, .screenRect)),
            ("removed during", wasRemoved(2, before: [1, 2], after: [1])),
            ("removed before", !wasRemoved(2, before: [1], after: [1])), ("still there", !wasRemoved(2, before: [1, 2], after: [1, 2])),
            ("error by the removal", [.geometryUncertain, .notOnScreen, .unavailable].allSatisfy(isExplainedByRemoval)),
            ("error of another kind", ![nil, .busy, .overloaded, .deadline, .leaseLost, .permissionMissing, .borderEmpty, .cancelled]
                .contains(where: isExplainedByRemoval)),
            ("sheet shown", isSheetShown(listed(9, 10, sheet))), ("window known before", !isSheetShown(listed(1, 10, sheet))),
            ("window of another app", !isSheetShown(listed(9, 11, sheet))), ("too small", !isSheetShown(listed(9, 10, b))),
            ("transparent", !isSheetShown(listed(9, 10, sheet, alpha: 0))),
            ("elsewhere", !isSheetShown(listed(9, 10, sheet.offsetBy(dx: 2000, dy: 0)))),
            ("same place", isSame(b, b)), ("moved", !isSame(b, b.offsetBy(dx: 1, dy: 0))),
        ]
        for (name, passed) in checks where !passed { Run.say("capture rule failed: \(name)") }
        Run.say("capture rules: \(checks.count { $0.1 }) of \(checks.count) passed")
        return checks.allSatisfy(\.1)
    }
}
