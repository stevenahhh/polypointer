import Foundation
import Testing

/// Finds built files that can post an event or move the cursor, by the functions that they ask the system for.
/// However the source is written, the call needs the function. Only looking it up by name at run time hides it.
///
/// It is a test and no part of scripts/audit-public, because that reads the history and builds nothing. So
/// everyone who runs the tests notices.
enum PostingScan {
    private static let functions: Set = [
        "_CGEventPost", "_CGEventPostToPid", "_CGEventPostToPSN", "_CGEventTapPostEvent", "_CGPostMouseEvent", "_CGPostKeyboardEvent",
        "_CGPostScrollWheelEvent", "_CGWarpMouseCursorPosition", "_CGDisplayMoveCursorToPoint", "_IOHIDPostEvent",
        "_IOHIDSetMouseLocation", "_AXUIElementPostKeyboardEvent",
    ]

    struct Failure: Error { let output: String }

    /// The files among these that need one of the functions.
    static func finds(in files: [String]) throws -> Set<String> {
        guard !files.isEmpty else { return [] }
        let lines = try run(["nm", "-A", "-u"] + files).split(separator: "\n")
        return Set(lines.compactMap { line in
            guard let end = line.range(of: ": "), let name = line.split(separator: " ").last, functions.contains(String(name)) else { return nil }
            return String(line[..<end.lowerBound])
        })
    }

    /// How the files make a verdict on events, by name.
    static func eventPermissions(in files: [String]) throws -> Set<String> {
        guard !files.isEmpty else { return [] }
        let names = Set(try run(["nm", "-j", "-u"] + files).split(separator: "\n").filter { $0.contains("11EventDriver0A10Permission") })
        guard !names.isEmpty else { return [] }
        let told = try run(["swift-demangle", "-compact"] + names.map(String.init)).split(separator: "\n")
        return Set(told.compactMap { $0.firstMatch(of: #/EventPermission\.(init\(.*?\)) ->/#).map { String($0.1) } })
    }

    @discardableResult static func run(_ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure(output: text) }
        return text
    }

    /// The object files of each module in Sources, from the build that these tests come from.
    static func builtFiles(of module: String) throws -> [String] {
        // From .build/.../Products/Debug/GuardKitTests.xctest to the folders of the modules.
        let products = Bundle(for: FakeClock.self).bundleURL.deletingLastPathComponent()
        let build = products.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Intermediates.noindex/Polypointer.build").appending(path: products.lastPathComponent)
        let folders = try FileManager.default.contentsOfDirectory(at: build, includingPropertiesForKeys: nil)
        return folders.filter { $0.lastPathComponent.hasPrefix(module + "-") }.flatMap { folder in
            (FileManager.default.enumerator(atPath: folder.path)?.compactMap { $0 as? String } ?? [])
                .filter { $0.hasSuffix(".o") }.map { folder.path + "/" + $0 }
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct PostingScanTests {
    private static let curried = """
        import CoreGraphics
        func one(_ event: CGEvent, _ place: CGEventTapLocation) { CGEvent.post(event)(tap: place) }
        """
    private static let renamed = """
        import CoreGraphics
        extension CGEvent {
            func two(_ place: CGEventTapLocation) {
                let send = post
                send(place)
            }
        }
        """
    private static let objectiveC = """
        #include <ApplicationServices/ApplicationServices.h>
        void three(CGEventRef event) { CGEventPost(kCGHIDEventTap, event); }
        """
    private static let fromATap = """
        #include <ApplicationServices/ApplicationServices.h>
        void four(CGEventTapProxy proxy, CGEventRef event) { CGEventTapPostEvent(proxy, event); }
        """
    private static let harmless = """
        import CoreGraphics
        // CGEventPost, event.post(tap: place)
        let text = "CGWarpMouseCursorPosition"
        func five(_ event: CGEvent) -> CGPoint { event.location }
        """

    /// Compiled and never run.
    @Test(arguments: [
        ("One.swift", curried, true), ("Two.swift", renamed, true), ("three.mm", objectiveC, true), ("four.c", fromATap, true),
        ("Five.swift", harmless, false),
    ])
    func theBuiltFileShowsIt(_ name: String, _ source: String, _ posts: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "posting-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: name).path, built = file + ".o"
        try source.write(toFile: file, atomically: true, encoding: .utf8)
        let compiler = name.hasSuffix(".swift") ? ["swiftc", "-parse-as-library", "-module-name", "Case"] : ["clang"]
        try PostingScan.run(compiler + ["-c", file, "-o", built])
        #expect(try PostingScan.finds(in: [built]) == (posts ? [built] : []))
    }

    /// The app may only ask the report. ProbeDriver compiles the files of the app too, and it alone measures the driver
    /// before the report says go.
    @Test func onlyProbeDriverGivesAVerdictOnEventsItself() throws {
        let app = try PostingScan.builtFiles(of: "PolypointerApp"), probe = try PostingScan.builtFiles(of: "ProbeDriver")
        #expect(try PostingScan.eventPermissions(in: app) == ["init(report: SystemKit.CapabilityReport)"])
        #expect(try PostingScan.eventPermissions(in: probe) == [
            "init(report: SystemKit.CapabilityReport)", "init(clicks: Swift.Bool, scrolls: Swift.Bool)",
        ])
    }

    /// Whoever posts elsewhere goes round the guard. ProbeDriver is not part of the product; its files that
    /// post are named.
    @Test func nobodyElsePosts() throws {
        let allowed: Set = [
            "GuardKit/SystemHands.o", "ProbeDriver/FocusHands.o", "ProbeDriver/Guard.o", "ProbeDriver/OverlayHelper.o",
            "ProbeDriver/OverlayInput.o", "ProbeDriver/Selftest.o", "ProbeDriver/SyntheticInput.o",
        ]
        var root = URL(filePath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        var found: Set<String> = []
        for module in try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Sources").path) where !module.hasPrefix(".") {
            let files = try PostingScan.builtFiles(of: module)
            #expect(!files.isEmpty, "no built file of \(module) was found, so nothing is known about it")
            found.formUnion(try PostingScan.finds(in: files).map { module + "/" + URL(filePath: $0).lastPathComponent })
        }
        #expect(found.contains("GuardKit/SystemHands.o"), "it sees the one that may")
        #expect(found.subtracting(allowed) == [])
    }
}
