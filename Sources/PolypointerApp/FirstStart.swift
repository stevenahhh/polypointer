import Foundation

/// Whether the person has seen the start page. Tests replace it.
struct FirstStart {
    private static let key = "HasSeenStartPage"

    var isNow: @MainActor () -> Bool = { !UserDefaults.standard.bool(forKey: FirstStart.key) }
    var end: @MainActor () -> Void = { UserDefaults.standard.set(true, forKey: FirstStart.key) }
}
