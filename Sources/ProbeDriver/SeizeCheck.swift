import Foundation
import HIDPointers
import MCPHost

/// `seize-gate --self-check`: what another program could try, with invented devices. It opens no device and
/// shows no window.
@MainActor
enum SeizeCheck {
    static func run() async -> Int32 {
        var failures = 0
        func check(_ name: String, _ holds: Bool) {
            if !holds { failures += 1 }
            Run.say("\(holds ? "PASS" : "FAIL")  \(name)")
        }

        check("a child of this program is proven", await answer(of: .simulated) == .seized)
        let held = SeizeHolder(.simulated, log: nil)
        _ = await held?.next(within: 5)
        held?.letGo()
        check("it ends when the socket closes", await held?.hasExited(within: 5) == true)
        check("a child with a plain pipe is refused", await said(directly: true) == OwnParent.Refusal.otherEnd.rawValue)
        check("a child of another program is refused", await said(directly: false) == OwnParent.Refusal.otherProgram.rawValue)
        let real = HoldOrder(seize: "ffff:0001", keep: "ffff:0002", moved: [2], once: true)
        check("without the window no child starts", SeizeHolder(real, log: nil) == nil)
        check("without the window no mouse is opened", isRefusedWithoutWindow(seize: true) && isRefusedWithoutWindow(seize: false))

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

        check("a run directory of gui-run is accepted", Run.isRunDirectory(place))
        let other = place + "/Documents", wide = place + "/pp-run-wide", alias = place + "/pp-run-link"
        mkdir(other, 0o700)
        mkdir(wide, 0o755)
        symlink(other, alias)
        for (name, path) in [("another name", other), ("readable by others", wide), ("a link", alias), ("none", place + "/pp-run-x")] {
            check("a run directory is refused: \(name)", !Run.isRunDirectory(path))
        }
        Run.say(failures == 0 ? "self-check passed; no device was opened" : "\(failures) checks FAILED")
        return failures == 0 ? ExitCode.ok : ExitCode.failure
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
        guard let executable = Bundle.main.executableURL else { return nil }
        let process = Process(), output = Pipe(), input = Pipe()
        process.executableURL = directly ? executable : URL(filePath: "/bin/sh")
        process.arguments = directly ? ["seize-gate", "--hold"] : ["-c", "\"$0\" seize-gate --hold; true", executable.path]
        (process.standardInput, process.standardOutput) = (input, output)
        guard (try? process.run()) != nil else { return nil }
        let data = await Task.detached { output.fileHandleForReading.readDataToEndOfFile() }.value
        let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return fields?["ev"] as? String == "notOpened" ? fields?["why"] as? String : nil
    }
}
