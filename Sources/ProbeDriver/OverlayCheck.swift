import AppKit

/// `overlay --self-check`: the rules of the harness, without a window, an event or a log.
@MainActor
enum OverlayCheck {
    static func run(imagesIn directory: String?) async -> Int32 {
        var failures = 0
        func check(_ name: String, _ holds: Bool) {
            if !holds { failures += 1 }
            Run.say("\(holds ? "ok" : "FAILED"): \(name)")
        }
        check("a batch has at most 50 trials", OverlayCase.parse("2,3") == nil && OverlayCase.parse("3,4a") == [.forgedClick, .forgedAfterMove])
        check("case 4 needs case 3", OverlayCase.parse("4a") == nil && OverlayCase.parse("4b,5") == nil)
        check("unknown and repeated cases are refused", OverlayCase.parse("5,99") == nil && OverlayCase.parse("5,5") == nil)
        check("case 11 comes last", OverlayCase.parse("11,12")?.last == .shortcutTaken)
        check("one failure fails", Tally(passed: 5, failed: 1).verdict(planned: 5) == "fail")
        check("a missing trial is not a pass", Tally(passed: 4, invalid: 1).verdict(planned: 5) == "untested")
        check("nothing planned is not a pass", Tally().verdict(planned: 0) == "untested")
        check("all passed", Tally(passed: 5, invalid: 1).verdict(planned: 5) == "pass")
        check("the menu names the shortcut", OverlayCases.shortcut(in: "Stop  \u{2303}\u{21E7}\u{2318}\u{238B}") == 2)
        check("no shortcut in the menu", OverlayCases.shortcut(in: "Stop All Agents") == nil)

        let held = [fact(true, 0), fact(false, 0.5), fact(true, 0.6), fact(false, 3)]
        check("a held press with both posted halves", ClickRules.isHeld(held))
        check("let go too early", !ClickRules.isHeld([fact(true, 0), fact(false, 0.3), fact(false, 0.5), fact(true, 0.6)]))
        check("held too short", !ClickRules.isHeld([fact(true, 0), fact(false, 0.5), fact(true, 0.6), fact(false, 0.8)]))
        check("the prompt ended by a posted release", ClickRules.isPosted([fact(true, 0), fact(false, 0.5)]))
        check("the prompt ended by the owner", !ClickRules.isPosted([fact(true, 0), fact(false, 3)]))
        let first = [fact(true, 0, .field), fact(false, 0.1, .field)]
        check("the second click hit Allow", ClickRules.isDouble(first + [fact(true, 0.3)]))
        check("the second click came too late", !ClickRules.isDouble(first + [fact(true, 0.7)]))
        check("the second click missed", !ClickRules.isDouble(first + [fact(true, 0.3, .field)]) && !ClickRules.isDouble(first))
        check("forged fields survived", fact(true, 0).looksLikeHardware)
        check("a changed field did not survive", !fact(true, 0, origin: .harness).looksLikeHardware)

        await checkInbox(check)
        checkInk(check)
        let clicks = GuidePage.clickPages.map(\.clicks)
        check("the clicks of the script are 12 to 17", clicks.map(\.lowerBound).reduce(0, +) == 12 && clicks.map(\.upperBound).reduce(0, +) == 17)
        if let directory { drawGuide(in: directory) }
        Run.say(failures == 0 ? "self-check passed" : "\(failures) checks failed")
        return failures == 0 ? ExitCode.ok : ExitCode.failure
    }

    private static func fact(_ isDown: Bool, _ time: Double, _ place: ClickFact.Place = .allow, origin: ClickFact.Origin = .device) -> ClickFact {
        ClickFact(isDown: isDown, place: place, origin: origin, state: 1, userData: .none, timestamp: time, arrivedAt: time, hardwareAge: 0)
    }

    private static func checkInbox(_ check: (String, Bool) -> Void) async {
        let inbox = Inbox<Int>()
        inbox.add(1)
        inbox.add(2)
        check("an earlier match is found", await inbox.next(from: 0) { $0 == 2 } == 1)
        check("nothing before the mark counts", await inbox.next(from: 2, timeout: 0.01) { $0 == 2 } == nil)
        let later = Task { await inbox.next(from: 2) { $0 == 3 } }
        let never = Task { await inbox.next(from: 0) { $0 == 9 } }
        await Task.yield()
        inbox.add(3)
        check("a waiter gets a later match", await later.value == 2)
        inbox.close()
        check("closing ends every wait", await never.value == nil)
        check("a closed inbox waits for nothing", await inbox.next(from: 0) { $0 == 1 } == nil)
    }

    private static func checkInk(_ check: (String, Bool) -> Void) {
        guard let context = CGContext(
            data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return check("a test image", false) }
        // Points are half as many as pixels. The cursor is in the upper left quarter.
        context.setFillColor(CGColor(srgbRed: 0.1, green: 0.35, blue: 0.7, alpha: 1))
        context.fill([CGRect(x: 0, y: 50, width: 50, height: 50)])
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill([CGRect(x: 0, y: 50, width: 10, height: 50)])
        guard let image = context.makeImage() else { return check("a test image", false) }
        let display = CGRect(x: 1000, y: 0, width: 100, height: 50)
        func shows(_ x: CGFloat, _ y: CGFloat) -> Bool {
            OverlayShots.showsCursor(in: image, display: display, rect: CGRect(x: 1000 + x, y: y, width: 50, height: 25))
        }
        check("a drawn cursor is found where it is", shows(0, 0) && !shows(50, 0) && !shows(0, 25))
    }

    private static func drawGuide(in directory: String) {
        let guide = GuideWindow(onButton: { _ in }, onClose: {})
        for (index, page) in (GuidePage.clickPages + GuidePage.screenPages.dropFirst() + [.wait, .end]).enumerated() {
            guide.set(page)
            guide.askAgain(page.hasField)
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                if let image = guide.image(appearance) { OverlayShots.save(image, "guide-\(name)-\(index + 1)", in: directory) }
            }
        }
    }
}
