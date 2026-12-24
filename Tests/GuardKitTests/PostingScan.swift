import Foundation
import Testing

/// Finds code that posts an event or moves the cursor, however it is laid out.
enum PostingScan {
    private static let names = [
        "post(tap:", "postToPid", "postToPSN", "CGEventPost", "CGPostMouse", "CGPostKeyboard", "CGWarpMouse", "CGDisplayMoveCursor",
        "IOHIDPostEvent", "AXUIElementPostKeyboardEvent", "tapPostEvent",
    ]

    static func finds(_ source: String) -> Bool {
        let code = bare(source)
        if names.contains(where: code.contains) { return true }
        // The function itself, to be called under another name.
        return code.firstRange(of: #/\.post(?![\w(])/#) != nil
    }

    /// The code without comments, backticks and the space that no word needs. Texts stay, because code can be inside.
    static func bare(_ source: String) -> String {
        let bytes = Array(source.utf8), quote = UInt8(ascii: "\"")
        var bare: [UInt8] = [], place = 0, depth = 0, isApart = false, isText = false, isLongText = false
        func starts(_ text: StaticString) -> Bool {
            let end = place + text.utf8CodeUnitCount
            return end <= bytes.count && bytes[place..<end].elementsEqual(UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount))
        }
        func isWord(_ byte: UInt8) -> Bool { byte >= 0x80 || byte == UInt8(ascii: "_") || (byte | 0x20) >= 0x61 && (byte | 0x20) <= 0x7A || byte >= 0x30 && byte <= 0x39 }
        while place < bytes.count {
            let byte = bytes[place]
            if depth > 0 {
                if starts("/*") { depth += 1; place += 2 } else if starts("*/") { depth -= 1; place += 2 } else { place += 1 }
                continue
            }
            if starts("\"\"\"") {
                isLongText.toggle()
                place += 3
                continue
            }
            if isText || isLongText {
                if byte == UInt8(ascii: "\\") { place += 1 } else if isText, byte == quote || byte == UInt8(ascii: "\n") { isText = false }
            } else if starts("//") {
                while place < bytes.count, bytes[place] != UInt8(ascii: "\n") { place += 1 }
                continue
            } else if starts("/*") {
                depth = 1
                place += 2
                continue
            } else if byte == quote {
                isText = true
            }
            if byte <= UInt8(ascii: " ") { isApart = true } else if byte != UInt8(ascii: "`") {
                if isApart, isWord(byte), let last = bare.last, isWord(last) { bare.append(UInt8(ascii: " ")) }
                isApart = false
                bare.append(byte)
            }
            place += 1
        }
        return String(decoding: bare, as: UTF8.self)
    }
}

@Suite struct PostingScanTests {
    @Test(arguments: [
        "event.post(tap: place)", "event.post(\n    tap: place)", "event.post(/* a /* b */ c */ tap // d\n : place)", "event . post ( tap : place )",
        "event.`post`(tap: place)", "let send = event.post\nsend(place)", "event\n    .postToPid(7)", "let text = \"a // b\"; event.postToPid(7)",
        "CGWarpMouseCursorPosition(point)",
    ])
    func layoutHidesNothing(_ source: String) {
        #expect(PostingScan.finds(source))
    }

    @Test(arguments: [
        "// event.post(tap: place)", "/* postToPid /* a */ postToPid */ let one = 1", "center.post(name: name, object: nil)", "gesture.post(permit, event)",
        "let text = \"\"\"\n // a \" quote\n \"\"\" // postToPid",
    ])
    func nothingElseIsFound(_ source: String) {
        #expect(!PostingScan.finds(source))
    }

    /// Whoever posts elsewhere goes round the guard. ProbeDriver is not part of the product; its files that
    /// post are named.
    @Test func nobodyElseInTheSourcesPosts() throws {
        let allowed: Set = [
            "GuardKit/SystemHands.swift", "ProbeDriver/FocusHands.swift", "ProbeDriver/Guard.swift", "ProbeDriver/OverlayHelper.swift",
            "ProbeDriver/OverlayInput.swift", "ProbeDriver/Selftest.swift", "ProbeDriver/SyntheticInput.swift",
        ]
        var root = URL(filePath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let sources = root.appending(path: "Sources").path + "/"
        let files = try #require(FileManager.default.enumerator(atPath: sources))
        var found: Set<String> = []
        for case let file as String in files where ["swift", "c", "m", "h"].contains(URL(filePath: file).pathExtension) {
            if try PostingScan.finds(String(contentsOfFile: sources + file, encoding: .utf8)) { found.insert(file) }
        }
        #expect(found.contains("GuardKit/SystemHands.swift"), "it reads the right folder")
        #expect(found.subtracting(allowed) == [])
    }
}
