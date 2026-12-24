import AppKit
import CoreGraphics
import Darwin
import SeatCore

struct LiveWindowServer: WindowServer {
    func windows() -> [WindowInfo]? {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[CFString: Any]] else { return nil }
        var processes: [Int32: (start: ProcessStart?, bundle: String?)] = [:]
        return list.compactMap { entry in
            guard let id = entry[kCGWindowNumber] as? UInt32, let pid = entry[kCGWindowOwnerPID] as? Int32 else { return nil }
            let process = processes[pid] ?? (
                Self.processStart(pid), NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            )
            processes[pid] = process
            // A null frame matches nothing, but keeps the window from being reported as closed.
            let frame = (entry[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
            return WindowInfo(
                window: WindowRef(pid: pid, windowID: id), frame: frame ?? .null,
                title: entry[kCGWindowName] as? String, layer: entry[kCGWindowLayer] as? Int ?? 0,
                isOnScreen: entry[kCGWindowIsOnscreen] as? Bool ?? false,
                appName: entry[kCGWindowOwnerName] as? String, bundleIdentifier: process.bundle,
                processStart: process.start
            )
        }
    }

    static func processStart(_ pid: Int32) -> ProcessStart? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessStart(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}
