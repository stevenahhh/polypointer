// ProbeTarget: a three-window AppKit fixture (windows A, B and C in one process) that
// reports what it observes as JSON lines to the ProbeDriver that launched it.
//   --control PATH  Unix-domain socket the driver listens on (without it, lines go to stdout)
//   --tag N         harness tag; only key events whose source user data equals N are
//                   logged with their identity. Every other key event is only counted.
//   --self-check    compares every frame that a command answers with the frame after the next
//                   layout, on windows that are never shown, that the password field keeps no key and
//                   that a menu opens after another; exits with 0 or 1
import AppKit

struct LaunchOptions {
    var controlPath: String?
    var tag: UInt64 = 0

    static func parse(_ arguments: [String]) -> LaunchOptions {
        var options = LaunchOptions()
        var rest = arguments.dropFirst().makeIterator()
        while let argument = rest.next() {
            switch argument {
            case "--control": options.controlPath = rest.next()
            case "--tag": options.tag = rest.next().flatMap { UInt64($0) } ?? 0
            default: break
            }
        }
        return options
    }
}

let options = LaunchOptions.parse(CommandLine.arguments)
let channel: Channel?
if let path = options.controlPath {
    guard let connected = Channel(path: path) else {
        FileHandle.standardError.write(Data("ProbeTarget: cannot connect to the control socket\n".utf8))
        exit(1)
    }
    channel = connected
} else {
    channel = nil
}

let probe = ProbeApp(recorder: Recorder(channel: channel, tag: options.tag))
let application = NSApplication.shared
if CommandLine.arguments.contains("--self-check") {
    application.setActivationPolicy(.prohibited)
    let results = [probe.checkFrames(), SecureEntry.check(), Attachment.check()]
    exit(results.contains(false) ? 1 : 0)
}
application.setActivationPolicy(.regular)
application.delegate = probe
application.run()
