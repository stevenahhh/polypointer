import CoreGraphics
import Foundation
import HIDPointers
import MCPHost

/// `seize-gate --self-check`: what another program could try, with invented devices. It opens no device and
/// shows no window. The first part starts child processes, so it does not run in the installed app, nor
/// wherever a grant is held; the result is then "not run".
@MainActor
enum SeizeCheck {
    static func run() async -> Int32 {
        var failures = 0
        func check(_ name: String, _ holds: Bool) {
            if !holds { failures += 1 }
            Run.say("\(holds ? "PASS" : "FAIL")  \(name)")
        }

        var refusal: SelfCheck.Refusal?
        do { _ = try SelfCheck.now() } catch { refusal = error }
        if let refusal { Run.say("the child processes are not checked here: \(refusal.rawValue)") } else { await children(check) }
        let real = HoldOrder(seize: "ffff:0001", keep: "ffff:0002", moved: [2], once: true)
        check("without the window no child starts", SeizeHolder(real, log: nil) == nil)
        check("without the window no mouse is opened", isRefusedWithoutWindow(seize: true) && isRefusedWithoutWindow(seize: false))

        check("a run marked as attended seizes nothing", SeizeGate.refusalToSeize(isRun: true, attended: true) != nil
            && SeizeGate.refusalToSeize(isRun: false, attended: false) != nil
            && SeizeGate.refusalToSeize(isRun: true, attended: false) == nil)

        let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left)
        let isPlain = move.map(HumanSentinel.isFromTouchDevice) == false
        move?.setIntegerValueField(.mouseEventSubtype, value: 3)  // NX_SUBTYPE_MOUSE_TOUCH
        check("only an event with the mark of a touch device is one of the trackpad",
              isPlain && move.map(HumanSentinel.isFromTouchDevice) == true)

        let place = NSTemporaryDirectory() + "pp-run-check-\(UUID().uuidString)"
        guard mkdir(place, 0o700) == 0 else { return ExitCode.failure }
        defer { try? FileManager.default.removeItem(atPath: place) }
        let kept = place + "/kept", link = place + "/link", new = place + "/new"
        let text = Data("of the person".utf8)
        check("a new file is written", Run.create(text, at: kept) && FileManager.default.contents(atPath: kept) == text)
        symlink(kept, link)
        symlink(new, new + "-link")
        check("an existing file stays", !Run.create(Data("x".utf8), at: kept) && !Run.create(Data("x".utf8), at: link)
            && FileManager.default.contents(atPath: kept) == text)
        check("a link to nothing is not followed", !Run.create(text, at: new + "-link") && access(new, F_OK) != 0)

        let gray = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
        _ = Run.create(text, at: place + "/shot.png")
        let saved = gray?.makeImage().map { image in ["shot", "new-shot"].map { OverlayShots.save(image, $0, in: place) } }
        check("a picture of overlay replaces none and says so", saved == [false, true] && FileManager.default.contents(atPath: place + "/shot.png") == text
            && FileManager.default.fileExists(atPath: place + "/new-shot.png"))

        check("a run directory of gui-run is accepted", Run.isRunDirectory(place))
        let other = place + "/Documents", wide = place + "/pp-run-wide", alias = place + "/pp-run-link"
        mkdir(other, 0o700)
        mkdir(wide, 0o755)
        symlink(other, alias)
        for (name, path) in [("another name", other), ("readable by others", wide), ("a link", alias), ("a link and a slash", alias + "/"), ("a link and a dot", alias + "/."), ("none", place + "/pp-run-x")] {
            check("a run directory is refused: \(name)", !Run.isRunDirectory(path))
        }
        guard failures == 0 else {
            Run.say("\(failures) checks FAILED")
            return ExitCode.failure
        }
        Run.say(refusal == nil ? "self-check passed; no device was opened" : "the other checks passed; no device was opened")
        return refusal == nil ? ExitCode.ok : ExitCode.notRun
    }

    private static func children(_ check: (String, Bool) -> Void) async {
        check("a child of this program is proven", await answer(of: .simulated) == .seized)
        let held = SeizeHolder(.simulated, log: nil)
        _ = await held?.next(within: 5)
        held?.letGo()
        check("it ends when the socket closes", await held?.hasExited(within: 5) == true)
        check("a child with a plain pipe is refused", await said(directly: true) == OwnParent.Refusal.otherEnd.rawValue)
        check("a child of another program is refused", await said(directly: false) == OwnParent.Refusal.otherProgram.rawValue)
    }

    private static func answer(of order: HoldOrder) async -> SeizeHolder.Event? {
        guard let child = SeizeHolder(order, log: nil) else { return nil }
        let answer = await child.next(within: 5)
        await child.end()
        return answer
    }

    private static func isRefusedWithoutWindow(seize: Bool) -> Bool {
        let mouse = HIDInterface(registryID: 1, name: DeviceName(vendor: 0xFFFF, product: 1), location: 1, usages: [.init(1, 2)])
        do throws(PointerReader.Failure) {
            _ = try PointerReader([mouse], seize: seize, whileAllowed: { SeizeGate.guide.isOnScreen }) { _ in }
            return false
        } catch { return error == .notAllowed }
    }

    /// What `--hold` answers when it is started without the socket: by this process, or by a shell.
    private static func said(directly: Bool) async -> String? {
        let hold = ["seize-gate", "--hold"], output = Pipe(), input = Pipe()
        let ends = (input.fileHandleForReading, output.fileHandleForWriting)
        if directly {
            guard (try? OwnChild.start(hold, input: ends.0.fileDescriptor, output: ends.1.fileDescriptor)) != nil else { return nil }
        } else {
            guard let executable = Bundle.main.executableURL,
                  let shell = try? ChildProcess.make(.shell, ["-c", "\"$0\" seize-gate --hold; true", executable.path])
            else { return nil }
            (shell.standardInput, shell.standardOutput) = ends
            guard (try? shell.run()) != nil else { return nil }
        }
        try? ends.1.close()
        let data = await Task.detached { output.fileHandleForReading.readDataToEndOfFile() }.value
        let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return fields?["ev"] as? String == "notOpened" ? fields?["why"] as? String : nil
    }
}
