import AppKit
import SeatCore
import Testing
@testable import OverlayUI
@testable import PolypointerApp

/// When the start page comes up by itself. No window is shown here.
@MainActor
struct OpeningTests {
    @Test func thePageComesUpAtEveryStartUntilThePersonHasClosedIt() async throws {
        let app = try TestApp(delegated: true, firstStart: true)
        #expect(app.pagesOpened == 1)
        #expect(app.isFirstStart.value)
        app.part?.pageClosed()
        #expect(!app.isFirstStart.value)
        await app.stop()

        let later = try TestApp(delegated: true)
        #expect(later.pagesOpened == 0)
        await later.stop()
    }

    @Test func noWindowComesUpWhenAnAgentStartsTheApp() async throws {
        let app = try TestApp(delegated: true, firstStart: true, arguments: ["Polypointer", RelaySocket.startsApp])
        #expect(app.pagesOpened == 0)
        #expect(app.isFirstStart.value)
        await app.stop()
    }

    @Test func thePersonGetsThePageByOpeningARunningAppAgain() async throws {
        let app = try TestApp(delegated: true), delegate = try #require(app.delegate)
        // Nothing listens yet, so it can be a relay.
        #expect(!delegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        #expect(app.pagesOpened == 0)
        try await app.start()
        #expect(!delegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        #expect(app.pagesOpened == 1)
        await app.stop()
    }
}
