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

    /// S7: the accepted limit. The window changed its size and went back between the lookups right before and
    /// right after the picture, and touched the picture call. A window that still has the other size at one of
    /// the lookups must be refused, so nothing explains wrong points then.
    static func explainsWrongPoints(
        _ change: String, began: UInt64, wayBack: ClosedRange<UInt64>, picture: ClosedRange<UInt64>,
        lookups: ClosedRange<UInt64>
    ) -> Bool {
        change == "resizeBack" && began >= lookups.lowerBound && wayBack.lowerBound <= lookups.upperBound
            && began <= picture.upperBound && wayBack.upperBound >= picture.lowerBound
    }

    /// S11: pictures without a cursor say something only if the system draws one at that place when asked to.
    static func whyCursorIsUntested(still: Int, wanted: Int, control: Int?) -> String? {
        if still < wanted { return "the pointer rested in \(still) of \(wanted) captures" }
        guard let control else { return "no control picture, or the pointer moved" }
        return control > 0 ? nil : "the control asked for the cursor and shows none"
    }

    /// S7: a picture call whose window closes may never be answered. The close then lies in the call if it came
    /// before the capture was given up. No other change ends a call that way.
    static func endOfCall(_ change: String, answered: UInt64?, givenUp: UInt64) -> UInt64? {
        answered ?? (change == "close" ? givenUp : nil)
    }

    /// What this process holds now, in megabytes. What the system keeps elsewhere for a picture call is not in it.
    static func memoryMB() -> Double? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? (Double(usage.ri_phys_footprint) / 1e5).rounded() / 10 : nil
    }

    /// S7: whether an image was handed out once the window had closed, wherever the close lay in the capture.
    static func isImageAfterClose(_ change: String, closed: UInt64, handedOut: UInt64) -> Bool {
        change == "close" && closed <= handedOut
    }

    /// S7: the accepted limit, fixed before screen run 13. Up to here an image after the close passes if it shows
    /// nothing but the window.
    static let closeLimitNs: UInt64 = 50_000_000

    static func isTooLate(closed: UInt64, handedOut: UInt64) -> Bool { handedOut > closed + closeLimitNs }

    /// S7 close: what one batch says about its late pictures, those handed out after the close. One that shows only the
    /// window in time, but differs from the ordinary one, is decided after the batch: it fails if the ordinary
    /// pictures are alike, and is untested if they differ by themselves or none could be compared.
    struct CloseBatch {
        enum Verdict { case passed, failed, undecided }

        private(set) var compared = 0, different = 0, undecided = 0

        /// `differentPixels` from another ordinary picture; nil when the two cannot be compared.
        mutating func addOrdinary(_ differentPixels: Int?) {
            compared += 1
            if differentPixels != 0 { different += 1 }
        }

        mutating func judgeLate(isOnlyWindow: Bool, differentPixels: Int?, closed: UInt64, handedOut: UInt64) -> Verdict {
            guard isOnlyWindow, !CaptureRules.isTooLate(closed: closed, handedOut: handedOut) else { return .failed }
            guard differentPixels != 0 else { return .passed }
            undecided += 1
            return .undecided
        }

        private var areOrdinaryAlike: Bool { compared > 0 && different == 0 }
        var failures: Int { areOrdinaryAlike ? undecided : 0 }
        var whyUntested: String? {
            guard undecided > 0, !areOrdinaryAlike else { return nil }
            return "\(undecided) late pictures that only differ: "
                + (compared == 0 ? "no ordinary one to compare" : "\(different) of \(compared) ordinary ones differ too")
        }
    }

    /// S5: the shadow must be what was refused. While normal pictures are refused too, or the refusal has
    /// another reason, the control proves nothing.
    static func isRefusedAsShadow(_ refusal: CaptureMeasurement.Refusal?, normal: (pictures: Int, trials: Int)) -> Bool {
        refusal == .border && normal.trials > 0 && normal.pictures == normal.trials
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
        case nil, .permissionMissing, .leaseLost, .borderEmpty, .busy, .overloaded, .usedUp, .deadline, .cancelled: false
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

    /// Fill window A and what is attached to B, so they must not come near anything that B draws itself. An
    /// orange cover did: half of the yellow button of an active window counted as the cover.
    static let coverColor = "8000FF", attachedColor = "00FFFF"

    static let sizeOfB = CGSize(width: 480, height: 400)
    /// Around B: the cover and the sheet reach beyond it, and S7 moves it to the right and makes it larger.
    private static let around = (left: 80.0, top: 40.0, right: 160.0, bottom: 160.0)
    static let room = CGSize(
        width: around.left + sizeOfB.width + around.right, height: around.top + sizeOfB.height + around.bottom)

    /// Where B goes on a display that shows `visible`, or nil without enough room. Both count from the
    /// top left, like the window server.
    static func placeOfB(in visible: CGRect) -> CGRect? {
        guard visible.width >= room.width, visible.height >= room.height else { return nil }
        let left = min(200, around.left + ((visible.width - room.width) / 2).rounded(.down))
        let top = min(120, around.top + ((visible.height - room.height) / 2).rounded(.down))
        return CGRect(origin: CGPoint(x: visible.minX + left, y: visible.minY + top), size: sizeOfB)
    }

    /// Where B goes so that the resting pointer lies on its background, away from the markers, or nil when the
    /// pointer is too near to an edge. So the mouse stays with the person.
    static func placeOfB(under pointer: CGPoint, in visible: CGRect) -> CGRect? {
        guard visible.width >= room.width, visible.height >= room.height else { return nil }
        let (left, right) = (visible.minX + around.left, visible.maxX - around.right - sizeOfB.width)
        let (top, bottom) = (visible.minY + around.top, visible.maxY - around.bottom - sizeOfB.height)
        for spot in [CGPoint(x: 150, y: 150), CGPoint(x: 330, y: 150), CGPoint(x: 150, y: 290), CGPoint(x: 330, y: 290)] {
            let x = min(max((pointer.x - spot.x).rounded(), left), right), y = min(max((pointer.y - spot.y).rounded(), top), bottom)
            let (dx, dy) = (pointer.x - x, pointer.y - y)
            let isClear = [(36.0, 66.0), (444, 66), (36, 364), (444, 364), (240, 215)].allSatisfy { hypot(dx - $0.0, dy - $0.1) > 45 }
            if (30...440).contains(dx), (64...360).contains(dy), isClear {
                return CGRect(origin: CGPoint(x: x, y: y), size: sizeOfB)
            }
        }
        return nil
    }

    /// Like the other, but nothing is attached to B, so it needs no room and may hang over an edge of the display.
    /// Also behind the menu bar, because ProbeTarget does not let AppKit move its windows out of there.
    static func placeOfB(aloneUnder pointer: CGPoint) -> CGRect {
        CGRect(origin: CGPoint(x: (pointer.x - 130).rounded(), y: (pointer.y - 150).rounded()), size: sizeOfB)
    }

    static func text(_ rect: CGRect) -> String {
        "x \(Double(rect.minX)), y \(Double(rect.minY)), \(Double(rect.width)) x \(Double(rect.height))"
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
        /// 1280 x 800 with menu bar and Dock, this Mac's sizes, a large one, one to the left, one above.
        let displays = [
            CGRect(x: 0, y: 37, width: 1280, height: 683), CGRect(x: 0, y: 38, width: 1512, height: 944),
            CGRect(x: 0, y: 39, width: 1800, height: 1130), CGRect(x: 0, y: 25, width: 2560, height: 1345),
            CGRect(x: -1920, y: 200, width: 1920, height: 1055), CGRect(x: 300, y: -1080, width: 1280, height: 763),
        ]
        let hasRoom = displays.allSatisfy { visible in
            guard let b = placeOfB(in: visible) else { return false }
            return visible.contains(CGRect(
                x: b.minX - around.left, y: b.minY - around.top, width: room.width, height: room.height))
        }
        /// A capture from 1 to 12.
        func isExplained(_ began: UInt64, _ wayBack: ClosedRange<UInt64>, _ change: String = "resizeBack") -> Bool {
            explainsWrongPoints(change, began: began, wayBack: wayBack, picture: 5...9, lookups: 4...10)
        }
        /// Measured on macOS 27.3 in an active window: the yellow button from its darkest to its lightest part,
        /// red, green, and the grey of an inactive one.
        let buttons = [
            Color(255, 147, 0), Color(250, 190, 9), Color(255, 227, 60), Color(242, 93, 84), Color(42, 193, 18), Color(75, 75, 75),
        ]
        let areFar = [coverColor, attachedColor].compactMap(Color.init(hex:)).allSatisfy { forbidden in
            !buttons.contains { $0.isNear(forbidden, PictureCheck.forbiddenTolerance) }
        }
        let edges = [
            CGPoint(x: 1, y: 600), CGPoint(x: 1799, y: 600), CGPoint(x: 900, y: 1168), CGPoint(x: 1799, y: 1168),
            CGPoint(x: 1, y: 1168), CGPoint(x: 900, y: 110), CGPoint(x: 900, y: 0), CGPoint(x: 1799, y: 12),
        ]
        func isClearOfB(_ pointer: CGPoint) -> Bool {
            let b = placeOfB(aloneUnder: pointer)
            let (dx, dy) = (pointer.x - b.minX, pointer.y - b.minY)
            let markers = [CGPoint(x: 36, y: 66), CGPoint(x: 444, y: 66), CGPoint(x: 36, y: 364), CGPoint(x: 444, y: 364), CGPoint(x: 240, y: 215)]
            return dy >= 64 && markers.allSatisfy { hypot(dx - $0.x, dy - $0.y) > 45 }
        }
        let handedOut: [UInt64] = [986_000_000, 991_300_000, 999_000_000, 981_700_000, 991_000_000, 1_010_700_000, 971_100_000]
        /// One late picture, 10 ms after the close, between the ordinary ones.
        func batch(_ before: [Int?], late: Int?, _ after: [Int?] = []) -> CloseBatch {
            var batch = CloseBatch()
            for pixels in before { batch.addOrdinary(pixels) }
            _ = batch.judgeLate(isOnlyWindow: true, differentPixels: late, closed: 0, handedOut: 10_000_000)
            for pixels in after { batch.addOrdinary(pixels) }
            return batch
        }
        func isUntested(_ batch: CloseBatch) -> Bool { batch.failures == 0 && batch.whyUntested != nil }
        let alike = batch([0, 0], late: 7, [0]), same = batch([0, 9], late: 0)
        let differ = [batch([0, 9], late: 7), batch([0], late: 7, [9]), batch([nil], late: 7)]
        var strict = CloseBatch()
        let atOnce = [
            strict.judgeLate(isOnlyWindow: false, differentPixels: 0, closed: 0, handedOut: 10_000_000),
            strict.judgeLate(isOnlyWindow: true, differentPixels: 0, closed: 0, handedOut: closeLimitNs + 1),
        ]
        let checks: [(String, Bool)] = [
            ("B and what surrounds it fit on every display", hasRoom),
            ("B under the resting pointer", [(900.0, 600.0), (250, 200), (1500, 900)].allSatisfy { x, y in
                placeOfB(under: CGPoint(x: x, y: y), in: displays[2]).map { b in
                    b.contains(CGPoint(x: x, y: y)) && displays[2].contains(CGRect(
                        x: b.minX - around.left, y: b.minY - around.top, width: room.width, height: room.height))
                } ?? false
            }),
            ("a pointer at the edge", [(5.0, 50.0), (1795, 1160)].allSatisfy { placeOfB(under: CGPoint(x: $0, y: $1), in: displays[2]) == nil }),
            ("B alone under a pointer at an edge", edges.allSatisfy(isClearOfB)),
            ("the cursor is tested only with its control", whyCursorIsUntested(still: 5, wanted: 5, control: 300) == nil
                && [(5, 0), (5, nil), (4, 300)].allSatisfy { whyCursorIsUntested(still: $0.0, wanted: 5, control: $0.1) != nil }),
            ("a display without room", placeOfB(in: CGRect(x: 0, y: 25, width: 1024, height: 550)) == nil),
            ("inside", isInside(5, 6, 5, 6)), ("starts before", !isInside(4, 6, 5, 9)), ("ends after", !isInside(6, 10, 5, 9)),
            ("resized and back in the picture call", isExplained(6, 7...8)),
            ("resized and back at the edges of the call", isExplained(4, 5...6) && isExplained(8, 10...11)),
            ("back only after the later lookup", !isExplained(6, 11...12)),
            ("over before the first lookup", !isExplained(0, 1...2)),
            ("in the listing or the encoding", !isExplained(2, 3...3) && !isExplained(11, 12...12)),
            ("another change in the picture call", !["resize", "move", "moveDisplay", "close"].contains {
                isExplained(6, 7...8, $0)
            }),
            ("the memory of the process", memoryMB().map { $0 > 1 && $0 < 10_000 } ?? false),
            ("a close in a call without an answer", endOfCall("close", answered: nil, givenUp: 9) == 9
                && endOfCall("close", answered: 7, givenUp: 9) == 7 && endOfCall("resize", answered: nil, givenUp: 9) == nil),
            ("the seven pictures of run 12, one after the close", handedOut.filter { isImageAfterClose("close", closed: 1_000_000_000, handedOut: $0) } == [1_010_700_000]),
            ("the limit after a close", !isTooLate(closed: 5, handedOut: 50_000_005) && isTooLate(closed: 5, handedOut: 50_000_006)),
            ("an image after a close before or in the call", [3, 7].allSatisfy { isImageAfterClose("close", closed: $0, handedOut: 9) }),
            ("an image before the close, or after another change", !isImageAfterClose("close", closed: 10, handedOut: 9)
                && !["resize", "resizeBack", "move", "moveDisplay"].contains { isImageAfterClose($0, closed: 3, handedOut: 9) }),
            ("a late picture differs, the ordinary ones do not", alike.failures == 1 && alike.whyUntested == nil),
            ("a late picture differs, and so do ordinary ones", differ.allSatisfy(isUntested)),
            ("a late picture differs, and there is no ordinary one", isUntested(batch([], late: 7))),
            ("a late picture without a difference", same.failures == 0 && same.whyUntested == nil),
            ("a late picture that is too late or shows something else", atOnce == [.failed, .failed] && strict.undecided == 0),
            ("refused as a shadow", isRefusedAsShadow(.border, normal: (5, 5))),
            ("refused for another reason", ![nil, .screenRect, .pictureSize].contains { isRefusedAsShadow($0, normal: (5, 5)) }),
            ("every picture is refused", !isRefusedAsShadow(.border, normal: (0, 5))),
            ("a normal picture is refused", !isRefusedAsShadow(.border, normal: (4, 5))),
            ("no normal picture was tried", !isRefusedAsShadow(.border, normal: (0, 0))),
            ("removed during", wasRemoved(2, before: [1, 2], after: [1])),
            ("removed before", !wasRemoved(2, before: [1], after: [1])), ("still there", !wasRemoved(2, before: [1, 2], after: [1, 2])),
            ("error by the removal", [.geometryUncertain, .notOnScreen, .unavailable].allSatisfy(isExplainedByRemoval)),
            ("error of another kind", ![nil, .busy, .overloaded, .deadline, .leaseLost, .permissionMissing, .borderEmpty, .cancelled]
                .contains(where: isExplainedByRemoval)),
            ("sheet shown", isSheetShown(listed(9, 10, sheet))), ("window known before", !isSheetShown(listed(1, 10, sheet))),
            ("window of another app", !isSheetShown(listed(9, 11, sheet))), ("too small", !isSheetShown(listed(9, 10, b))),
            ("transparent", !isSheetShown(listed(9, 10, sheet, alpha: 0))),
            ("elsewhere", !isSheetShown(listed(9, 10, sheet.offsetBy(dx: 2000, dy: 0)))),
            ("title bar buttons are not forbidden", areFar),
            ("same place", isSame(b, b)), ("moved", !isSame(b, b.offsetBy(dx: 1, dy: 0))),
        ]
        for (name, passed) in checks where !passed { Run.say("capture rule failed: \(name)") }
        Run.say("capture rules: \(checks.count { $0.1 }) of \(checks.count) passed")
        return checks.allSatisfy(\.1)
    }
}
