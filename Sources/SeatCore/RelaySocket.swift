/// Where the app listens and the relay connects.
public enum RelaySocket {
    /// Relative to the home directory of the user both run as.
    public static let pathInHome = "Library/Application Support/Polypointer/run/relay.sock"
    /// The app's last byte on a connection whose client was told everything. JSON never contains it, and
    /// the relay does not pass it on.
    public static let everythingTold: UInt8 = 0x04
}
