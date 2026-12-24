import AppKit
import Testing
@testable import OverlayUI
@testable import PolypointerApp
@testable import SystemKit

/// What is off, why, and what the menu says about it.
@MainActor
@Suite struct FeatureTests {
    private static func report(_ verdict: String, build: String = "X") -> CapabilityReport {
        let gates = Gate.allCases.map { #""\#($0.rawValue)": {"verdict": "\#(verdict)", "subVerdicts": {}}"# }
        return CapabilityReport(json: Data(#"{"\#(build)": {\#(gates.joined(separator: ","))}}"#.utf8), osBuild: "X")
    }

    private static func features(
        _ report: CapabilityReport, _ environment: [String: String] = [:], included: Set<Gate> = Set(Gate.allCases)
    ) -> Features { Features(report: report, environment: environment, included: included) }

    @Test func onlyAPassedGateOfThisBuildWithItsCodeTurnsAFeatureOn() {
        for gate in Gate.allCases {
            #expect(Self.features(Self.report("go")).whyOff(gate) == nil)
            #expect(Self.features(Self.report("go", build: "Y")).whyOff(gate) == .buildNotMeasured)
            #expect(Self.features(Self.report("untested")).whyOff(gate) == .notMeasured)
            #expect(Self.features(Self.report("no-go")).whyOff(gate) == .failed)
            #expect(Self.features(Self.report("go"), included: []).whyOff(gate) == .notIncluded)
        }
    }

    @Test(arguments: ["1", "0", "", "false"]) func theSwitchOnlyTurnsPrivateFeaturesOff(_ value: String) {
        let environment = [Features.publicOnlySwitch: value]
        for verdict in ["go", "no-go", "untested"] {
            let with = Self.features(Self.report(verdict), environment), without = Self.features(Self.report(verdict))
            for gate in Gate.allCases {
                #expect(with.whyOff(gate) == (gate.isPrivate ? .forcedOff : without.whyOff(gate)))
            }
        }
        #expect(Gate.allCases.filter(\.isPrivate) == [.sameAppFocusPrivate, .keyHoldPrivate])
    }

    @Test func theMenuListsEveryFeatureWithItsReason() throws {
        let app = try TestApp(capabilities: Self.report("go"), environment: [Features.publicOnlySwitch: "1"])
        let list = try #require(app.composition.menu.items().first { $0.submenu != nil }?.submenu?.items)
        #expect(list.count == Gate.allCases.count)
        #expect(list.count { $0.subtitle == "Off: Polypointer was started with public features only." } == 2)
        #expect(list.count { $0.subtitle == "Off: not part of this version." } == Gate.allCases.count - 2)
    }

    @Test func aMissingPermissionIsNamedUntilItIsGranted() throws {
        let app = try TestApp()
        app.granted.set([.screenRecording])
        #expect(app.menuTitles.contains("Accessibility is not allowed"))
        #expect(!app.menuTitles.contains("Screen Recording is not allowed"))
        app.granted.set([.accessibility])
        #expect(app.menuTitles.contains("Screen Recording is not allowed"))
        // No feature that is on needs it.
        #expect(!app.menuTitles.contains("Input Monitoring is not allowed"))
        app.granted.set([.accessibility, .screenRecording])
        #expect(!app.menuTitles.contains { $0.hasSuffix("is not allowed") })
    }

    @Test(arguments: [true, false]) func inputMonitoringIsAskedForOnlyByTheSecondMouse(_ isOn: Bool) throws {
        let app = try TestApp(drivers: Drivers(gated: isOn ? [.mouseSeize] : []), capabilities: Self.report("go"))
        #expect(app.access.requests == (isOn ? [.inputMonitoring] : []))
        app.granted.set([])
        #expect(app.menuTitles.contains("Input Monitoring is not allowed") == isOn)
    }

    @Test func theAppsItemsAreInTheMenuAndQuitQuits() async throws {
        let app = try TestApp()
        app.overlay.menuItems.first?.menu.map { $0.delegate?.menuNeedsUpdate?($0) }
        let quit = try #require(app.overlay.menuItems.first { $0.title == "Quit Polypointer" })
        _ = quit.target?.perform(quit.action, with: quit)
        #expect(app.quits == 1)
    }

    @Test func bothLanguagesHaveEveryText() {
        let english = AppText(languages: ["en"]), korean = AppText(languages: ["ko"])
        for gate in Gate.allCases { #expect(english.feature(gate, nil) != korean.feature(gate, nil)) }
        for permission in SystemKit.Permission.allCases { #expect(english.missing(permission) != korean.missing(permission)) }
    }
}
