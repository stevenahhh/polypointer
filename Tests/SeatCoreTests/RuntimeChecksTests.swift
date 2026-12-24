import Foundation
import Testing
@testable import SeatCore

/// SeatCore is optimised in debug builds. Whatever stops a wrong program there without optimisation still has to.
@Suite struct RuntimeChecksTests {
    @Test func aFailedAssertionStopsTheProgram() async {
        RuntimeChecks.assertion(true)
        await #expect(processExitsWith: .signal(SIGTRAP)) { RuntimeChecks.assertion(false) }
    }

    @Test func aFailedPreconditionStopsTheProgram() async {
        RuntimeChecks.precondition(true)
        await #expect(processExitsWith: .signal(SIGTRAP)) { RuntimeChecks.precondition(false) }
    }

    @Test func anOverflowStopsTheProgram() async {
        #expect(RuntimeChecks.sum(.max, 0) == .max)
        await #expect(processExitsWith: .signal(SIGTRAP)) { _ = RuntimeChecks.sum(.max, 1) }
    }

    @Test func anIndexOutOfBoundsStopsTheProgram() async {
        #expect(RuntimeChecks.element(0, of: [7]) == 7)
        await #expect(processExitsWith: .signal(SIGTRAP)) { _ = RuntimeChecks.element(1, of: [7]) }
    }

    @Test func twoChangesAtOnceStopTheProgram() async {
        let counter = RuntimeChecks.Counter()
        counter.change {}
        #expect(counter.value == 1)
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let counter = RuntimeChecks.Counter()
            counter.change { counter.change {} }
        }
    }
}
