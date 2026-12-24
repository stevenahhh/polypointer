/// A window of another process, identified the way the window server names it.
public struct WindowRef: Hashable, Sendable {
    public let pid: Int32
    public let windowID: UInt32

    public init(pid: Int32, windowID: UInt32) {
        self.pid = pid
        self.windowID = windowID
    }
}

/// One agent seat. Only the engine creates seats; `slot` is 0..<4 and picks the cursor color,
/// `serial` is unique for the life of the engine, so a reused slot is a different seat.
public struct SeatID: Hashable, Sendable, CustomStringConvertible {
    public let slot: Int
    public let serial: UInt64

    @_spi(PermitMint) public init(slot: Int, serial: UInt64) {
        self.slot = slot
        self.serial = serial
    }

    public var description: String { "seat\(slot)#\(serial)" }
}

/// A point in window coordinates (points, origin at the window's top left).
public struct WindowPoint: Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// An opaque element reference issued by a driver. It expires when the driver says so.
public struct ElementRef: Hashable, Sendable {
    public let token: String

    public init(token: String) { self.token = token }
}

/// What an intent acts on inside the leased window.
public enum Target: Hashable, Sendable {
    case element(ElementRef)
    case point(WindowPoint)
}
