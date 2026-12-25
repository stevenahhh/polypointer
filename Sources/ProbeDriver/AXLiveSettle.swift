import Foundation

/// The window of ProbeTarget is not complete when accessibility first shows it: macOS adds a part to a button of the title bar some hundred
/// milliseconds later (runs 18 and 19, `ax-live --windows`: 15 elements, then 16). A round that begins before that sees the window change
/// between its two looks. So no round begins before two looks in a row show the same window.
enum AXLiveSettle {
    /// The pause between two looks, and how long the harness looks at most.
    static let pause = Duration.milliseconds(200)
    static let seconds = 10.0

    /// Looks until two looks in a row are equal. A look that could not read the window is equal to nothing, not to another one that
    /// could not either. `isOver` is asked after each look that does not end it.
    @MainActor
    static func wait(
        look: () async -> [String]?, pause: () async -> Void, isOver: () -> Bool
    ) async -> (looks: Int, isSettled: Bool) {
        var looks = 0, last: [String]?
        while true {
            let now = await look()
            looks += 1
            if let now, now == last { return (looks, true) }
            last = now
            if isOver() { return (looks, false) }
            await pause()
        }
    }
}
