import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.hid
import Security

enum Grant: String, CaseIterable {
    case accessibility, inputMonitoring, screenRecording

    /// Checks without prompting; macOS judges the responsible process, which is this app
    /// only when LaunchServices started it (see `Identity.launchedByLaunchServices`).
    var isGranted: Bool {
        switch self {
        case .accessibility: AXIsProcessTrusted()
        case .inputMonitoring: IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        case .screenRecording: CGPreflightScreenCaptureAccess()
        }
    }

    static var missing: [Grant] { allCases.filter { !$0.isGranted } }
}

enum Identity {
    static var report: [String: Any] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        return [
            "pid": Int(getpid()),
            "ppid": Int(getppid()),
            "launchedByLaunchServices": getppid() == 1,
            "bundleIdentifier": Bundle.main.bundleIdentifier ?? "none",
            "signingIdentifier": signingIdentifier ?? "unsigned",
            "executable": executable.hasPrefix(home) ? "~" + executable.dropFirst(home.count) : executable,
        ]
    }

    private static var signingIdentifier: String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(), &info) == errSecSuccess,
              let dictionary = info as? [String: Any]
        else { return nil }
        return dictionary[kSecCodeInfoIdentifier as String] as? String
    }
}
