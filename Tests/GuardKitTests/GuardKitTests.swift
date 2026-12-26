import CoreGraphics
import Dispatch
import SeatCore
import Testing
@testable import GuardKit

@Suite struct PersonPrivacyTests {
    /// The text of a key of the person goes into the monitor, and nothing of it comes out.
    @Test func nothingThatThePersonTypesIsKept() throws {
        let marker = "비밀-marker-7731"
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 7, keyDown: true))
        let characters = Array(marker.utf16)
        key.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
        let signal = try #require(TapPersonMonitor.signal(.keyDown, key, tag: 42))
        var seen = ""
        dump(signal, to: &seen)
        #expect(!seen.contains(marker) && !seen.contains("7"))
    }

    @Test func theTapAsksForGesturesOfTheTrackpad() {
        for type in [18, 19, 20, 29, 30, 31, 32] { #expect(TapPersonMonitor.mask & 1 << type != 0) }
    }

    @Test func onlyTheTagOfThisAppIsNotThePerson() throws {
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 7, keyDown: true))
        #expect(TapPersonMonitor.signal(.keyDown, key, tag: 42) == .input)
        key.setIntegerValueField(.eventSourceUserData, value: 42)
        #expect(TapPersonMonitor.signal(.keyDown, key, tag: 42) == nil)
        #expect(TapPersonMonitor.signal(.keyDown, key, tag: 43) == .input)
        #expect(TapPersonMonitor.signal(.tapDisabledByTimeout, key, tag: 42) == .lost)
    }
}
