import CoreGraphics
import SeatCore
import SystemKit

/// A button or key that Polypointer holds down through the system.
public enum HeldInput: Hashable, Sendable {
    /// 0 is the left button, 1 the right one.
    case button(UInt32)
    /// `flags` are the modifiers that the event of letting go carries.
    case key(code: UInt16, flags: UInt64)
}

/// Where the button or key is held down.
public enum InputSink: Hashable, Sendable {
    case session
    /// The left button, in a window of one process.
    case process(WindowSpot)
}

public struct HoldID: Hashable, Sendable {
    let number: UInt64

    init(number: UInt64) { self.number = number }
}

/// Tells somebody who outlives this process what it holds down. The order is what protects the person:
/// `willHold` before the event that presses, `didRelease` after the event that lets go.
public protocol HoldReporting: Sendable {
    /// False when nobody would let go. A backend that holds input then offers nothing.
    var isAvailable: Bool { get }
    /// Returns once it is known there. Nil: press nothing. After `limit` it is let go even if this process
    /// still runs, because it may hang.
    func willHold(_ input: HeldInput, in sink: InputSink, for limit: Duration) async -> HoldID?
    /// Never waits.
    func didRelease(_ hold: HoldID)
    /// Never waits. If it is still held after `limit`, it is let go; an earlier end stays.
    func letGoSoon(_ hold: HoldID, within limit: Duration)
    /// Calls `lost` once, from any thread, as soon as nobody would let go any more; at once if that is so
    /// already. A gesture asks for this before it presses anything.
    func whenLost(_ lost: @escaping @Sendable () -> Void) -> any HoldWatch
}

public protocol HoldWatch: Sendable {
    func stop()
}

/// What the app tells the watchdog. There is no message that presses anything. It has a fixed size, no text
/// and nothing about the person.
enum HoldMessage: Equatable {
    case hold(HoldID, HeldInput, InputSink, limit: Duration, tag: Int64)
    case released(HoldID)
    /// Asks only for an answer.
    case check(UInt64)
    case letGoSoon(HoldID, within: Duration)

    static let size = 11 * 8
    static let longestHold = Duration.seconds(60)
    private static let version: UInt64 = 1

    var bytes: [UInt8] {
        var words = [UInt64](repeating: 0, count: Self.size / 8)
        switch self {
        case .released(let id):
            words[0] = Self.version | 2 << 8
            words[1] = id.number
        case .check(let number):
            words[0] = Self.version | 3 << 8
            words[1] = number
        case .letGoSoon(let id, let limit):
            words[0] = Self.version | 4 << 8
            words[1] = id.number
            words[6] = UInt64(max(1, limit / .milliseconds(1)))
        case .hold(let id, let input, let sink, let limit, let tag):
            var isKey: UInt64 = 0, isProcess: UInt64 = 0
            words[1] = id.number
            switch input {
            case .button(let number): words[2] = UInt64(number)
            case .key(let code, let flags): (isKey, words[2], words[3]) = (1, UInt64(code), flags)
            }
            if case .process(let spot) = sink {
                isProcess = 1
                words[4] = Double(spot.point.x).bitPattern
                words[5] = Double(spot.point.y).bitPattern
                words[7] = UInt64(UInt32(bitPattern: spot.window.pid)) | UInt64(spot.window.windowID) << 32
                (words[8], words[9]) = (spot.start.seconds, spot.start.microseconds)
            }
            words[6] = UInt64(max(1, limit / .milliseconds(1)))
            words[10] = UInt64(bitPattern: tag)
            words[0] = Self.version | 1 << 8 | isKey << 16 | isProcess << 24
        }
        return words.flatMap { word in (0..<8).map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) } }
    }

    /// Nil when anything about it is not as `bytes` writes it.
    init?(bytes: some Collection<UInt8>) {
        guard bytes.count == Self.size else { return nil }
        let bytes = Array(bytes)
        let words = (0..<Self.size / 8).map { word in
            (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[word * 8 + $1]) << ($1 * 8) }
        }
        let id = HoldID(number: words[1])
        if words[0] == Self.version | 2 << 8 {
            self = .released(id)
        } else if words[0] == Self.version | 3 << 8 {
            self = .check(words[1])
        } else if words[0] == Self.version | 4 << 8, words[6] <= 60_000 {
            self = .letGoSoon(id, within: .milliseconds(Int64(words[6])))
        } else {
            let input: HeldInput
            switch (words[0] >> 16 & 0xFF, words[2]) {
            case (0, 0..<32): input = .button(UInt32(words[2]))
            case (1, 0...UInt64(UInt16.max)): input = .key(code: UInt16(words[2]), flags: words[3])
            default: return nil
            }
            let sink: InputSink
            switch words[0] >> 24 {
            case 0: sink = .session
            case 1:
                let pid = Int32(truncatingIfNeeded: words[7])
                let point = CGPoint(x: Double(bitPattern: words[4]), y: Double(bitPattern: words[5]))
                guard pid > 1, point.x.isFinite, point.y.isFinite, input == .button(0) else { return nil }
                sink = .process(WindowSpot(
                    window: WindowRef(pid: pid, windowID: UInt32(words[7] >> 32)), start: ProcessStart(seconds: words[8], microseconds: words[9]),
                    point: point
                ))
            default: return nil
            }
            guard words[6] <= 60_000 else { return nil }
            self = .hold(id, input, sink, limit: .milliseconds(Int64(words[6])), tag: Int64(bitPattern: words[10]))
        }
        guard self.bytes == bytes else { return nil }
    }
}

/// What the watchdog answers to a hold and to a check, and once with `ready` when it can let go of input.
struct HoldAnswer: Equatable {
    static let size = 16
    static let ready = HoldAnswer(number: 0, isKnown: true)

    let number: UInt64
    let isKnown: Bool

    var bytes: [UInt8] {
        [number, isKnown ? 1 : 0].flatMap { word in (0..<8).map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) } }
    }

    init(number: UInt64, isKnown: Bool) {
        self.number = number
        self.isKnown = isKnown
    }

    init(bytes: ArraySlice<UInt8>) {
        let bytes = Array(bytes)
        number = (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[$1]) << ($1 * 8) }
        isKnown = bytes[8] == 1
    }
}
