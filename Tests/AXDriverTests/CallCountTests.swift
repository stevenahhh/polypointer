import CoreGraphics
import SeatCore
import Testing
@testable import AXDriver
@testable import SystemKit

/// How often the app is asked. Each question can take a millisecond, and the lane is held meanwhile.
@Suite struct CallCountTests {
    /// Rows with four texts and a button each, in tables that scroll. The driver reads 1500 elements at most.
    private func setUp(elements: Int, tables: Int) async throws -> (Harness, ElementRef) {
        let harness = Harness()
        harness.app.add(8, "AXScrollArea")
        var next: Int32 = 100
        var target: Int32 = 0
        for table in 0..<tables {
            next += 1
            let parent = next
            harness.app.add(parent, "AXTable", to: 8)
            for number in 0..<(elements / 6 / tables) {
                next += 1
                let row = next
                harness.app.add(row, "AXRow", to: parent)
                for text in 0..<4 {
                    next += 1
                    harness.app.add(next, "AXStaticText", value: .text("mail \(table) \(number) \(text)"), to: row)
                }
                next += 1
                harness.app.addButton(next, "Delete", to: row)
                if target == 0 { target = next }
            }
        }
        _ = try await harness.observe()
        return (harness, try #require(harness.driver.references.reference(to: FakeApp.element(target), in: FakeApp.leased)))
    }

    /// Of two tables side by side each is an item, so the last look reads the whole table again.
    @Test(arguments: [100, 1400, 5000], [1, 2]) func onlyTheFirstLookReadsTheWholeWindow(elements: Int, tables: Int) async throws {
        let (harness, ref) = try await setUp(elements: elements, tables: tables)
        let app = harness.app
        let start = app.questions
        _ = try await harness.observe()
        let observed = app.questions
        _ = try await harness.perform(.click(.element(ref)))
        let clicked = app.questions
        #expect(app.pressed.count == 1)
        for _ in 0..<2 { _ = try await harness.signals(ref) }
        _ = try await harness.perform(.click(.element(ref)))
        // Beyond one look at the window, what is asked grows with the item and not with the window.
        if tables == 1 { #expect(clicked - observed < observed - start + 150) }
        #expect(app.questions - clicked < 7 * (observed - start) + 300)
        print("CALLS, \(elements) elements, \(tables) tables: observe \(observed - start), click \(clicked - observed), approved click \(app.questions - clicked)")
    }
}
