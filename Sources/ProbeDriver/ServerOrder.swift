import CoreGraphics
import Foundation

/// What the window server said about the order of the windows during a trial, front to back.
struct ServerOrder {
    /// Readings in a row with the same windows in the same order. It was so at the latest at `firstEnd`, when
    /// the first of them had returned, and at least until `lastStart`, when the last of them began.
    struct Stretch: Equatable {
        let windows: [Int]
        let firstEnd: Double
        var lastStart: Double
    }

    static func isInFront(_ one: Int, of other: Int, in windows: [Int]) -> Bool {
        guard let first = windows.firstIndex(of: one), let second = windows.firstIndex(of: other) else { return false }
        return first < second
    }

    private(set) var stretches: [Stretch] = []
    private(set) var reads = 0
    /// Between two readings up to `settle`, and after it.
    private(set) var longestGapMs = 0.0
    private(set) var lateGapMs = 0.0
    private var isSettled = false
    private var lastEnd: Double?

    mutating func add(_ windows: [Int], from start: Double, to end: Double) {
        reads += 1
        if let lastEnd {
            let gap = (end - lastEnd) * 1000
            if isSettled { lateGapMs = max(lateGapMs, gap) } else { longestGapMs = max(longestGapMs, gap) }
        }
        lastEnd = end
        if stretches.last?.windows == windows {
            stretches[stretches.count - 1].lastStart = start
        } else {
            stretches.append(Stretch(windows: windows, firstEnd: end, lastStart: start))
        }
    }

    /// What follows is only the watch for late effects.
    mutating func settle() { isSettled = true }

    /// The order of the named windows only: "ABC", then every change with its time after `start`.
    func story(_ names: [Int: String], since start: Double) -> [(ms: Double, order: String)] {
        var told: [(ms: Double, order: String)] = []
        for stretch in stretches {
            let order = stretch.windows.compactMap { names[$0] }.joined()
            if told.last?.order != order { told.append(((stretch.firstEnd - start) * 1000, order)) }
        }
        return told
    }

    /// How long `one` stood in front of `other`: as seen, and at most, counting the time between two readings.
    func msInFront(_ one: Int, of other: Int) -> (seen: Double, atMost: Double) {
        var seen = 0.0, atMost = 0.0, first: Int?
        func close(_ start: Int, _ end: Int) {
            seen += max(0, stretches[end].lastStart - stretches[start].firstEnd)
            let from = start > 0 ? stretches[start - 1].lastStart : stretches[start].firstEnd
            let to = end + 1 < stretches.count ? stretches[end + 1].firstEnd : stretches[end].lastStart
            atMost += max(0, to - from)
        }
        for (index, stretch) in stretches.enumerated() {
            let isInFront = stretch.windows.firstIndex(of: one).flatMap { a in
                stretch.windows.firstIndex(of: other).map { a < $0 }
            } ?? false
            if isInFront, first == nil { first = index }
            if !isInFront, let start = first {
                close(start, index - 1)
                first = nil
            }
        }
        if let start = first { close(start, stretches.count - 1) }
        return (seen * 1000, atMost * 1000)
    }

    /// Pairs of a window of the target and one of another application that stood in front of it at the start
    /// and behind it at any later reading. Windows that came or went meanwhile say nothing.
    func passed(by target: Set<Int>) -> Int { passes(by: target).count }

    /// The same with the time at which the first of them was seen.
    func passes(by target: Set<Int>) -> (count: Int, firstAt: Double?) {
        guard let before = stretches.first?.windows else { return (0, nil) }
        func places(_ windows: [Int]) -> [Int: Int] {
            Dictionary(windows.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let old = places(before)
        var pairs: Set<[Int]> = [], firstAt: Double?
        for stretch in stretches.dropFirst() {
            let new = places(stretch.windows)
            for mine in target {
                guard let was = old[mine], let isNow = new[mine] else { continue }
                for (other, place) in old where !target.contains(other) && place < was {
                    if let there = new[other], there > isNow {
                        pairs.insert([mine, other])
                        firstAt = firstAt ?? stretch.firstEnd
                    }
                }
            }
        }
        return (pairs.count, firstAt)
    }
}

@MainActor
protocol ServerWatch: AnyObject {
    func start()
    /// Goes on for `settle` seconds, because the window server follows an application a moment later.
    func stop(settle: Double) async -> ServerOrder
    /// The same, but the watch goes on, for effects that come late.
    func look(settle: Double) async -> ServerOrder
}

/// Reads the list of the window server over and over on a thread of its own, but only during a trial.
@MainActor
final class LiveServerWatch: ServerWatch {
    private final class Loop: @unchecked Sendable {
        private let lock = NSLock()
        private var order = ServerOrder()
        private var runs = true

        func read() {
            let start = ProcessInfo.processInfo.systemUptime
            let windows = LiveServerWatch.windows()
            let end = ProcessInfo.processInfo.systemUptime
            lock.withLock { if runs { order.add(windows, from: start, to: end) } }
        }

        func look() -> ServerOrder {
            read()
            return lock.withLock {
                defer { order.settle() }
                return order
            }
        }

        var isRunning: Bool { lock.withLock { runs } }

        func end() -> ServerOrder {
            read()
            return lock.withLock {
                runs = false
                return order
            }
        }
    }

    private var loop: Loop?

    /// All windows on the screen, front to back.
    nonisolated static func windows() -> [Int] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return (list as? [[CFString: Any]] ?? []).compactMap { $0[kCGWindowNumber] as? Int }
    }

    func start() {
        let loop = Loop()
        loop.read()
        self.loop = loop
        let thread = Thread {
            while loop.isRunning {
                loop.read()
                usleep(500)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop(settle: Double) async -> ServerOrder {
        if settle > 0 { try? await Task.sleep(for: .seconds(settle)) }
        defer { loop = nil }
        return loop?.end() ?? ServerOrder()
    }

    func look(settle: Double) async -> ServerOrder {
        try? await Task.sleep(for: .seconds(settle))
        return loop?.look() ?? ServerOrder()
    }
}
