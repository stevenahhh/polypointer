import Foundation
import Testing
@testable import SystemKit

struct CapabilitiesTests {
    private static let build = "26C62"

    private func report(_ gates: String, build: String? = build) -> CapabilityReport {
        CapabilityReport(json: Data(#"{"26C62": \#(gates)}"#.utf8), osBuild: build)
    }

    private func isOff(_ report: CapabilityReport) -> Bool {
        !report.isBuildMeasured && Gate.allCases.allSatisfy { report[$0] == .untested }
    }

    @Test func measuredBuildReportsItsVerdicts() {
        let report = report(#"{"mouse-seize": {"verdict": "go", "subVerdicts": {}}, "key-hold": {"verdict": "no-go", "subVerdicts": {}}}"#)
        #expect(report.isBuildMeasured)
        #expect(report[.mouseSeize].verdict == .go)
        #expect(report[.keyHold].verdict == .noGo)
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
    }

    @Test func subVerdictsCountNextToTheGateVerdict() {
        let gate = report(#"{"browser-background": {"verdict": "go", "subVerdicts": {"launch": "go", "cross-origin": "no-go"}}}"#)[.browserBackground]
        #expect(gate.verdict == .go)
        #expect(gate.sub("launch") == .go && gate.sub("cross-origin") == .noGo && gate.sub("not-listed") == .untested)
    }

    @Test func damagedEntryLeavesTheOthersReadable() {
        let report = report(#"{"key-hold": 7, "mouse-seize": {"verdict": "go", "subVerdicts": {}}}"#)
        #expect(report[.keyHold] == .untested && report[.mouseSeize].verdict == .go)
    }

    /// Every place in a capability file that would not be read as it is written.
    private func misread(_ data: Data) throws -> [String] {
        guard let builds = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ["file"] }
        return builds.flatMap { build, value -> [String] in
            guard let gates = value as? [String: Any] else { return [build] }
            let results = CapabilitiesFile.results(in: data, osBuild: build) ?? [:]
            return gates.flatMap { name, value -> [String] in
                guard let entry = value as? [String: Any], let parts = entry["subVerdicts"] as? [String: Any],
                      let result = Gate(rawValue: name).flatMap({ results[$0] })
                else { return [name] }
                let wrong = parts.filter { $0.value as? String != result.sub($0.key).rawValue }.map { "\(name).\($0.key)" }
                return entry["verdict"] as? String == result.verdict.rawValue ? wrong : wrong + ["\(name).verdict"]
            }
        }
    }

    @Test(arguments: [
        (#"{"verdict": "go", "subVerdicts": {"autorepeat": "untested"}}"#, []),
        (#"{"verdict": "go", "subVerdicts": {"autorepeat": {"verdict": "go"}}}"#, ["key-hold.autorepeat"]),
        (#"{"verdict": "go", "subVerdicts": {"autorepeat": "GO"}}"#, ["key-hold.autorepeat"]),
        (#"{"verdict": {"verdict": "go"}, "subVerdicts": {}}"#, ["key-hold.verdict"]),
        (#"{"verdict": "go"}"#, ["key-hold"]),
    ])
    func misreadPlacesAreNoticed(_ gate: String, _ expected: [String]) throws {
        #expect(try misread(Data(#"{"26C62": {"key-hold": \#(gate)}}"#.utf8)) == expected)
    }

    /// Holds for the empty file and for generated content: a generator that writes another layout
    /// fails here instead of turning features off silently.
    @Test func bundledFileUsesTheLayoutThatIsRead() throws {
        let url = try #require(Bundle.module.url(forResource: "capabilities", withExtension: "json"))
        let data = try Data(contentsOf: url)
        #expect(try misread(data) == [])
        #expect(isOff(CapabilityReport(json: data, osBuild: "no such build")))
    }

    @Test func runningSystemNamesItsBuild() throws {
        #expect(try #require(CapabilityReport.currentOSBuild()).isEmpty == false)
        #expect(CapabilityReport.bundled().osBuild == CapabilityReport.currentOSBuild())
    }
}
