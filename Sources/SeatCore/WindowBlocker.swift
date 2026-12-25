/// What lies over a window and keeps it from being used until it is closed.
public enum WindowBlocker: String, Hashable, Sendable {
    /// A sheet of the window itself. Its elements are among those of the window.
    case sheet
    /// A dialog that holds up the whole app. It is a window of its own.
    case dialog
}
