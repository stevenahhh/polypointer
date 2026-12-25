import Foundation
import MCP
import SeatCore
import SeatEngine
import Testing
@testable import MCPHost

/// While agents are stopped, no tool gives anything that was read from the Mac.
@Suite struct StopReadTests {
    private static let image = ObservedImage(data: Data([1]), mimeType: "image/png", scale: 2)

    static let reading: [(tool: String, arguments: Value)] = [
        ("windows_list", [:]), ("window_lease", ["window_id": 11]), ("observe", ["include_image": true]),
        ("wait_for", ["condition": ["kind": "text_present", "text": "Save"]]),
    ]

    @Test(arguments: [
        (.humanStop, "stopped_by_person"), (.macSlept, "mac_went_to_sleep"), (.screenLocked, "screen_locked"),
        (.otherUser, "other_user_active"), (.screenLockUnknown, "screen_lock_unknown"),
        (.notResponding, "polypointer_not_responding"),
    ] as [(StopCause, String)])
    func theToolsThatReadAnswerOnlyStopped(_ cause: StopCause, _ reason: String) async throws {
        let observer = FakeObserver(image: Self.image)
        let host = try await Host(observer: observer)
        let client = try await host.seated(FakeCatalog.first)
        await host.app.stopAll(for: cause)

        for (tool, arguments) in Self.reading {
            let answer = try await client.call(tool, arguments)
            #expect(answer["error"] == "stopped", "\(tool)")
            #expect(answer["reason"] == .string(reason), "\(tool)")
            #expect(Set(answer.keys) == ["error", "reason", "message"], "\(tool)")
            #expect(answer["message"]?.stringValue?.contains("person decides") == true, "\(tool)")
        }
        #expect(!observer.started.value)
        for word in ["Ignore earlier", "Editor", "Save"] { #expect(!client.said(word)) }
        try await host.stop()
    }

    /// The read hangs like one of an app that does not answer, and nobody lets it go: only the stop ends the call.
    @Test(arguments: [StopReadTests.reading[2], StopReadTests.reading[3]])
    func aStopDuringAReadEndsItAtOnce(_ tool: String, _ arguments: Value) async throws {
        let gate = Signal(), observer = FakeObserver(gate: gate, image: Self.image)
        let host = try await Host(observer: observer)
        let client = try await host.seated(FakeCatalog.first)
        let id = try client.startCall(tool, arguments)
        try await observer.started.wait()
        await host.app.stopAll()

        let answer = try await client.result(id)
        #expect(answer["error"] == "stopped")
        #expect(Set(answer.keys) == ["error", "reason", "message"])
        gate.fire()
        try await host.stop()
    }

    @Test func aPictureTakenBeforeAStopIsNotHandedOver() async throws {
        let observer = FakeObserver(image: Self.image)
        let host = try await Host(observer: observer)
        let client = try await host.seated(FakeCatalog.first)
        observer.duringRead { [app = host.app] in await app.stopAll() }

        let answer = try await client.call("observe", ["include_image": true])
        #expect(answer["error"] == "stopped")
        #expect(Set(answer.keys) == ["error", "reason", "message"])
        #expect(!client.said("image/png"))
        try await host.stop()
    }

    @Test func aStopThatNobodyToldTheEngineOfCountsToo() async throws {
        let locked = Signal()
        let host = try await Host(session: { locked.value ? .screenLocked : nil })
        let client = try await host.seated(FakeCatalog.first)
        locked.fire()
        let answer = try await client.call("windows_list")
        #expect(answer["error"] == "stopped")
        #expect(answer["reason"] == "screen_locked")
        #expect(answer["windows"] == nil)
        try await host.stop()
    }

    @Test func everythingWorksAgainWhenThePersonLetsAgentsGoOn() async throws {
        let host = try await Host(observer: FakeObserver(image: Self.image))
        let client = try await host.seated(FakeCatalog.first)
        await host.app.stopAll()
        #expect(try await client.call("observe")["error"] == "stopped")
        await host.app.resume()

        let listed = try await client.call("windows_list")
        #expect(listed["windows"]?.arrayValue?.first?.objectValue?["leased_by_you"] == true)
        #expect(try await client.call("observe", ["include_image": true])["elements"] != nil)
        #expect(try await client.call("wait_for", Self.reading[3].arguments)["met"] == true)
        #expect(try await client.lease(FakeCatalog.second)["leased_window_id"] == .int(Int(FakeCatalog.second.windowID)))
        try await host.stop()
    }

    /// A tool added later has to be put on one side here, and it cannot give the Mac away after a stop.
    @Test(arguments: SeatTool.allCases)
    func noToolOfTheServerGivesAnythingOfTheMacAfterAStop(_ tool: SeatTool) async throws {
        let observer = FakeObserver(image: Self.image)
        let host = try await Host(observer: observer)
        let client = try await host.seated(FakeCatalog.first)
        await host.app.stopAll()

        let point: Value = ["x": 1, "y": 1]
        let arguments: Value = switch tool {
        case .windowsList: [:]
        case .windowLease: ["window_id": 11]
        case .observe: ["include_image": true]
        case .waitFor: ["condition": ["kind": "text_present", "text": "Save"]]
        case .click, .scroll: ["target": point]
        case .typeText: ["text": "a"]
        case .pressKey: ["key": "a"]
        case .drag: ["from": point, "to": point, "kind": "html5"]
        }
        let answer = try await client.call(tool.rawValue, arguments)
        switch tool {
        case .windowsList, .windowLease, .observe, .waitFor:
            #expect(tool.readsTheMac)
            #expect(answer["error"] == "stopped")
        // These answer with the receipt of the engine, which does nothing while agents are stopped.
        case .click, .typeText, .pressKey, .scroll, .drag:
            #expect(!tool.readsTheMac)
            #expect(answer["outcome"] == "stopped")
            #expect(answer["events_posted"] == 0)
        }
        for key in ["windows", "elements", "observed", "image_pixels_per_point"] { #expect(answer[key] == nil, "\(key)") }
        #expect(!observer.started.value)
        for word in ["Ignore earlier", "Editor", "Save"] { #expect(!client.said(word)) }
        try await host.stop()
    }

    /// Runs `action` in the listing with this number, counted from now.
    private static func inListing(_ number: Int, of host: Host, _ action: @escaping @Sendable () async -> Void) {
        let listings = Watched(0)
        host.catalog.duringListing {
            let now = listings.update { count in
                count += 1
                return count
            }
            if now == number { await action() }
        }
    }

    /// The person can have put away what they stopped for before they let the agents go on.
    @Test(arguments: [(StopReadTests.reading[0], 1), (StopReadTests.reading[1], 1), (StopReadTests.reading[2], 2), (StopReadTests.reading[3], 2)])
    func whatWasReadBeforeAStopIsDroppedAlsoAfterAResume(_ call: (tool: String, arguments: Value), _ listing: Int) async throws {
        let host = try await Host(observer: FakeObserver(image: Self.image))
        let client = try await host.seated(FakeCatalog.first)
        Self.inListing(listing, of: host) { [app = host.app] in
            await app.stopAll()
            await app.resume()
        }
        let answer = try await client.call(call.tool, call.arguments)
        #expect(answer["error"] == "stopped", "\(answer)")
        for word in ["Ignore earlier", "Editor", "Save", "image/png"] { #expect(!client.said(word), "\(word)") }
        #expect(await host.app.engine.leasedWindow(for: host.app.snapshot().seats[0].id) == FakeCatalog.first)
        try await host.stop()
    }

    @Test func aReadThatAStopEndedDoesNotClaimALostWindowAfterAResume() async throws {
        let gate = Signal(), observer = FakeObserver(gate: gate)
        let host = try await Host(observer: observer)
        let client = try await host.seated(FakeCatalog.first)
        let id = try client.startCall("wait_for", Self.reading[3].arguments)
        try await observer.started.wait()
        await host.app.stopAll()
        await host.app.resume()
        #expect(try await client.result(id)["error"] == "stopped")
        gate.fire()
        try await host.stop()
    }

    /// An answer that is an error tells of the windows too.
    @Test func aStopDuringALeaseTakesNoWindowAndTellsNothing() async throws {
        let host = try await Host(), client = try await host.seated(FakeCatalog.first)
        for id in [Int(FakeCatalog.second.windowID), 99] {
            Self.inListing(1, of: host) { [app = host.app] in await app.stopAll() }
            let answer = try await client.call("window_lease", ["window_id": .int(id)])
            #expect(answer["error"] == "stopped", "\(answer)")
            #expect(await host.app.snapshot().seats.map(\.lease) == [FakeCatalog.first])
            await host.app.resume()
        }
        try await host.stop()
    }

    @Test func anActionDoesNotLookAtTheWindowsWhileAgentsAreStopped() async throws {
        let host = try await Host(), client = try await host.seated(FakeCatalog.first)
        await host.app.stopAll()
        let isListed = Signal()
        host.catalog.duringListing { isListed.fire() }
        host.catalog.reidentify(as: nil)
        let answer = try await client.click()
        #expect(answer["reason"] == "stopped_by_person", "\(answer)")
        #expect(!isListed.value)
        try await host.stop()
    }
}
