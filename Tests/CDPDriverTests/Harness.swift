import CoreGraphics
import Foundation
import SeatCore
import Synchronization
@testable import CDPDriver

/// The window list of the system.
final class FakeWindows: BrowserWindowListing {
    private let listed: Mutex<[BrowserWindow]?>

    init(_ windows: [BrowserWindow]? = [BrowserWindow(id: 41, frame: Fixture.frame, title: "Board")]) { listed = Mutex(windows) }

    func windows(of pid: Int32) -> [BrowserWindow]? { listed.withLock { $0 } }

    func set(_ windows: [BrowserWindow]?) { listed.withLock { $0 = windows } }
}

/// The driver over the fake browser, already connected.
struct Harness: Sendable {
    let browser: FakeBrowser
    let windows: FakeWindows
    let clock: FakeClock
    let host: BrowserHost
    let driver: BrowserDriver

    init(
        browser: FakeBrowser = FakeBrowser(), windows: FakeWindows = FakeWindows(), clock: FakeClock = FakeClock(),
        verdicts: BrowserVerdicts = Fixture.dragOnly
    ) async throws {
        self.browser = browser
        self.windows = windows
        self.clock = clock
        let host = BrowserHost(
            profile: BrowserProfile(directory: URL(filePath: "/nonexistent/polypointer-tests"))!, verdicts: verdicts,
            launcher: nil, opener: browser, clock: clock
        )
        self.host = host
        driver = BrowserDriver(host: host, windows: windows)
        try await within { try await host.connect(pid: getpid(), endpoint: Fixture.endpoint, isPersons: false, within: .seconds(5)) }
    }

    func observe() async throws -> PageObservation {
        try await within { [driver] in try await driver.observe(Fixture.window) }
    }
}
