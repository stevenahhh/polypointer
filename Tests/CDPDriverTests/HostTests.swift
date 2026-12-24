import Foundation
import SeatCore
import Synchronization
import Testing
@testable import CDPDriver

struct HostTests {
    private static let endpointText = "9222\n\(Fixture.endpoint.path)"

    private static func withProfile(_ body: (BrowserProfile) async throws -> Void) async throws {
        let directory = URL.temporaryDirectory.appending(path: "polypointer-host-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(BrowserProfile(directory: directory)!)
    }

    private static func host(
        _ profile: BrowserProfile, _ browser: FakeBrowser = FakeBrowser(), verdict: BrowserVerdicts = BrowserVerdicts(),
        clock: FakeClock = FakeClock(), launcher: FakeLauncher?
    ) -> BrowserHost {
        BrowserHost(profile: profile, verdicts: verdict, launcher: launcher, opener: browser, clock: clock)
    }

    /// Writes the port file as Chrome does, first empty and then complete.
    private static func launcher(_ profile: BrowserProfile, count: @escaping @Sendable ([String]) -> Void = { _ in }) -> FakeLauncher {
        FakeLauncher { arguments in
            count(arguments)
            let file = profile.directory.appending(path: BrowserEndpoint.fileName)
            try Data().write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: Data(endpointText.utf8))
            try handle.close()
            return getpid()
        }
    }

    private static func refusal(_ open: @escaping @Sendable () async throws(BrowserRefusal) -> Void) async throws -> BrowserRefusal? {
        try await within {
            do throws(BrowserRefusal) {
                try await open()
                return nil
            } catch {
                return error
            }
        }
    }

    private static func opening(_ host: BrowserHost, for requester: BrowserRequester) async throws -> BrowserRefusal? {
        try await refusal { () throws(BrowserRefusal) in try await host.open(for: requester) }
    }

    @Test func anAgentIsToldWhichStepThePersonMustTake() async throws {
        try await Self.withProfile { profile in
            let launches = Mutex(0)
            let host = Self.host(profile, launcher: Self.launcher(profile) { _ in launches.withLock { $0 += 1 } })
            let refusal = try #require(try await Self.opening(host, for: .agent))
            #expect(refusal == .onlyThePersonMayLaunch(menuStep: BrowserHost.menuStep))
            #expect(refusal.description.contains(BrowserHost.menuStep))
            #expect(launches.withLock { $0 } == 0)
        }
    }

    @Test func oneBrowserIsStartedAndUsedAgain() async throws {
        try await Self.withProfile { profile in
            let launches = Mutex<[[String]]>([])
            let host = Self.host(profile, launcher: Self.launcher(profile) { arguments in launches.withLock { $0.append(arguments) } })
            let pids = try await within {
                async let first = host.open(for: .person)
                async let second = host.open(for: .person)
                return try await [first, second]
            }
            #expect(pids == [getpid(), getpid()])
            // Once it runs, an agent may use it: nothing is launched.
            #expect(try await Self.opening(host, for: .agent) == nil)
            let arguments = try #require(launches.withLock { $0.count == 1 ? $0[0] : nil })
            // What the counted runs of the browser gate had. Another list needs new runs.
            #expect(arguments == [
                "--user-data-dir=\(profile.directory.path(percentEncoded: false))", "--remote-debugging-port=0",
                "--no-first-run", "--no-default-browser-check", "--use-mock-keychain",
                "--disable-background-timer-throttling", "--disable-backgrounding-occluded-windows",
                "--disable-renderer-backgrounding", "--no-startup-window",
            ])
        }
    }

    @Test func theProfileSavesNoPasswordsAndGoesIntoNoBackup() async throws {
        try await Self.withProfile { profile in
            let file = profile.directory.appending(path: "Default/Preferences")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"credentials_enable_service":true,"profile":{"name":"Agent","password_manager_enabled":true},"zoom":2}"#.utf8).write(to: file)
            let seen = Mutex<JSONValue?>(nil)
            let host = Self.host(profile, launcher: Self.launcher(profile) { _ in
                seen.withLock { $0 = (try? Data(contentsOf: file)).flatMap(JSONValue.init(parsing:)) }
            })
            #expect(try await Self.opening(host, for: .person) == nil)
            #expect(seen.withLock { $0 } == [
                "credentials_enable_service": false, "profile": ["name": "Agent", "password_manager_enabled": false], "zoom": 2,
            ], "off before Chrome starts, and nothing else changed")
            #expect(try profile.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        }
    }

    /// As the gate measured it. A browser goes on running after its last window was closed.
    @Test func itsFirstWindowOpensBehindTheOthers() async throws {
        try await Self.withProfile { profile in
            let browser = FakeBrowser()
            browser.setPages([])
            let host = Self.host(profile, browser, launcher: Self.launcher(profile))
            browser.after { if $0.method == "Target.createTarget" { browser.setPages([FakeBrowser.Page()]) } }
            func windowsOpened() -> Int { browser.commands.filter { $0.method == "Target.createTarget" }.count }
            for opened in 1...2 {
                let refusal = try await Self.opening(host, for: .person)
                #expect(refusal == nil)
                let steps = browser.commands.filter { $0.session == nil && $0.method != "Target.attachToTarget" }
                let first = steps.prefix(4).map(\.method)
                #expect(first == ["Browser.getVersion", "Target.setDiscoverTargets", "Target.getTargets", "Target.createTarget"])
                #expect(steps[1].params == ["discover": true])
                #expect(steps[3].params == ["url": "about:blank", "newWindow": true, "background": true])
                #expect(windowsOpened() == 1, "after \(opened) requests")
            }
            browser.setPages([])
            let agent = try await Self.opening(host, for: .agent)
            #expect(agent == nil && windowsOpened() == 1, "an agent opens none without a go")
            let person = try await Self.opening(host, for: .person)
            #expect(person == nil && windowsOpened() == 2)
        }
    }

    @Test func aBrowserThatOpensNoWindowIsNotReachable() async throws {
        try await Self.withProfile { profile in
            let browser = FakeBrowser()
            browser.setPages([])
            browser.on { $0.method == "Target.createTarget" ? .error(-32000, "Failed to open a new tab") : nil }
            let host = Self.host(profile, browser, launcher: Self.launcher(profile))
            let refusal = try await Self.opening(host, for: .person)
            #expect(refusal == .notReachable)
        }
    }

    @Test func aGoVerdictLetsAnAgentStartIt() async throws {
        try await Self.withProfile { profile in
            let host = Self.host(profile, verdict: BrowserVerdicts(launch: .go), launcher: Self.launcher(profile))
            let refusal = try await Self.opening(host, for: .agent)
            #expect(refusal == nil)
        }
    }

    @Test func aBrowserLeftOpenIsFoundAgain() async throws {
        try await Self.withProfile { profile in
            try profile.create()
            try Data(Self.endpointText.utf8).write(to: profile.directory.appending(path: BrowserEndpoint.fileName))
            try FileManager.default.createSymbolicLink(
                atPath: profile.directory.appending(path: "SingletonLock").path(percentEncoded: false),
                withDestinationPath: "some-host.local-\(getpid())"
            )
            let host = Self.host(profile, launcher: nil)
            #expect(try await within { try await host.open(for: .agent) } == getpid())
        }
    }

    @Test func aStaleAddressIsNotUsed() async throws {
        try await Self.withProfile { profile in
            try profile.create()
            let file = profile.directory.appending(path: BrowserEndpoint.fileName)
            try Data(Self.endpointText.utf8).write(to: file)
            let isRemoved = Mutex(false)
            let host = Self.host(profile, launcher: FakeLauncher { _ in
                isRemoved.withLock { $0 = !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) }
                throw CocoaError(.executableLoad)
            })
            #expect(try await Self.opening(host, for: .person) == .launchFailed)
            #expect(isRemoved.withLock { $0 })
        }
    }

    @Test func aBrowserThatNeverListensIsGivenUp() async throws {
        try await Self.withProfile { profile in
            let clock = FakeClock()
            let host = Self.host(profile, clock: clock, launcher: FakeLauncher { _ in getpid() })
            let opening = Task { try await Self.opening(host, for: .person) }
            try await within { await clock.waitForSleeper(dueWithin: .seconds(20)) }
            clock.advance(by: .seconds(20))
            #expect(try await opening.value == .notReachable)
        }
    }

    @Test func withoutAMeasuredMethodNobodyStartsIt() async throws {
        try await Self.withProfile { profile in
            let host = Self.host(profile, launcher: nil)
            let refusal = try await Self.opening(host, for: .person)
            #expect(refusal == .noLaunchMethod)
        }
    }

    @Test func closingAsksOnlyTheBrowserOfThisApp() async throws {
        try await Self.withProfile { profile in
            try profile.create()
            try Data(Self.endpointText.utf8).write(to: profile.directory.appending(path: BrowserEndpoint.fileName))
            for isPersons in [false, true] {
                let browser = FakeBrowser()
                let host = Self.host(profile, browser, launcher: nil)
                try await within {
                    if isPersons {
                        try await host.attachToPersonsBrowser(pid: getpid(), profile: profile.directory)
                    } else {
                        try await host.connect(pid: getpid(), endpoint: Fixture.endpoint, isPersons: false, within: .seconds(5))
                    }
                    await host.close()
                }
                #expect(browser.commands.contains { $0.method == "Browser.close" } != isPersons)
                #expect(host.link(for: getpid()) == nil)
            }
        }
    }

    @Test func aChromeThatWouldNotAskThePersonIsNotAttached() async throws {
        try await Self.withProfile { profile in
            let browser = FakeBrowser()
            let host = Self.host(profile, browser, launcher: nil)
            let attach = { @Sendable () async throws(BrowserRefusal) in
                try await host.attachToPersonsBrowser(pid: getpid(), profile: profile.directory)
            }
            // The person has not turned remote debugging on.
            #expect(try await Self.refusal(attach) == .noConsent)
            try profile.create()
            try Data(Self.endpointText.utf8).write(to: profile.directory.appending(path: BrowserEndpoint.fileName))
            browser.on { $0.method == "Browser.getVersion" ? .result(["product": "Chrome/143.0.1.2"]) : nil }
            #expect(try await Self.refusal(attach) == .noConsent)
            #expect(host.link(for: getpid()) == nil)
            #expect(browser.commands.map(\.method) == ["Browser.getVersion"])
        }
    }

    @Test func aProfileOfThePersonIsNeverTheProfileOfTheApp() {
        let library = URL.applicationSupportDirectory
        for path in ["Google/Chrome", "google/chrome/Default", "Google/Chrome Beta", "Chromium", "", "../Application Support/Google/Chrome"] {
            #expect(BrowserProfile(directory: library.appending(path: path)) == nil, "\(path)")
        }
        #expect(BrowserProfile(directory: BrowserProfile.standard.directory) == .standard)
    }

    @Test func aLinkToThePersonsProfileIsSeenThrough() throws {
        let link = URL.temporaryDirectory.appending(path: "polypointer-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: .applicationSupportDirectory)
        defer { try? FileManager.default.removeItem(at: link) }
        #expect(BrowserProfile(directory: link.appending(path: "Google/Chrome")) == nil)
    }
}
