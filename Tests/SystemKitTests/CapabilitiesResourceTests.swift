import Foundation
import Testing
@testable import SystemKit

struct CapabilitiesTests {
    private static let build = "26C62"

    private func report(_ gates: String, build: String? = build) -> CapabilityReport {
        CapabilityReport(json: Data(#"{"26C62": \#(gates)}"#.utf8), osBuild: build)
    }

    private func isOff(_ report: CapabilityReport) -> Bool {
        !report.isBuildMeasured && Gate.allCases.allSatisfy { report[$0] == .untested && !report[$0].isGo }
    }

    @Test func measuredBuildReportsItsVerdicts() {
        let report = report(#"{"mouse-seize": {"verdict": "go", "subVerdicts": {}}, "key-hold": {"verdict": "no-go", "subVerdicts": {}}}"#)
        #expect(report.isBuildMeasured)
        #expect(report[.mouseSeize].isGo)
        #expect(report[.keyHold].verdict == .noGo && !report[.keyHold].isGo)
        #expect(report[.sameAppFocus].verdict == .untested)
    }

    @Test(arguments: ["26C63", "26C6", "", nil] as [String?])
    func unknownBuildTurnsEveryGateOff(_ build: String?) {
        #expect(isOff(report(#"{"mouse-seize": {"verdict": "go", "subVerdicts": {}}}"#, build: build)))
    }

    @Test(arguments: [nil, "", "{", "[]", "null", #"{"26C62": []}"#, #"{"26C62": {"mouse-seize": "go"}}"#,
                      #"{"26C62": {"mouse-seize": {"verdict": "go"}}}"#,
                      #"{"26C62": {"mouse-seize": {"verdict": "go", "subVerdicts": []}}}"#] as [String?])
    func unreadableContentTurnsEveryGateOff(_ json: String?) {
        #expect(isOff(CapabilityReport(json: json.map { Data($0.utf8) }, osBuild: Self.build)))
    }

    @Test(arguments: [#""GO""#, #""maybe""#, "true", "1", "null", #"{"verdict": "go"}"#])
    func unknownValueIsUntested(_ value: String) {
        let report = report(#"{"key-hold": {"verdict": \#(value), "subVerdicts": {}}, "browser-background": {"verdict": "go", "subVerdicts": {"launch": \#(value)}}}"#)
        #expect(report[.keyHold].verdict == .untested)
        #expect(report[.browserBackground].sub("launch") == .untested)
        #expect(!report[.browserBackground].isGo)
    }

    @Test func subVerdictsCountNextToTheGateVerdict() {
        let gate = report(#"{"browser-background": {"verdict": "go", "subVerdicts": {"launch": "go", "cross-origin": "no-go"}}}"#)[.browserBackground]
        #expect(gate.verdict == .go)
        #expect(gate.sub("launch") == .go && gate.sub("cross-origin") == .noGo && gate.sub("not-listed") == .untested)
        #expect(!gate.isGo)
    }

    @Test func damagedEntryLeavesTheOthersReadable() {
        let report = report(#"{"key-hold": 7, "mouse-seize": {"verdict": "go", "subVerdicts": {}}}"#)
        #expect(!report[.keyHold].isGo && report[.mouseSeize].isGo)
    }

    /// Holds for the empty file and for generated content: every entry must be readable, so a
    /// generator that writes another layout fails here instead of turning features off silently.
    @Test func bundledFileUsesTheLayoutThatIsRead() throws {
        let url = try #require(Bundle.module.url(forResource: "capabilities", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let builds = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        for (build, value) in builds {
            let gates = try #require(value as? [String: Any])
            let results = try #require(CapabilitiesFile.results(in: data, osBuild: build))
            #expect(Set(results.keys.map(\.rawValue)) == Set(gates.keys))
        }
        #expect(isOff(CapabilityReport(json: data, osBuild: "no such build")))
    }

    @Test func runningSystemNamesItsBuild() throws {
        #expect(try #require(CapabilityReport.currentOSBuild()).isEmpty == false)
        #expect(CapabilityReport.bundled().osBuild == CapabilityReport.currentOSBuild())
    }
}
