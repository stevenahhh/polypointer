import CoreGraphics
import SeatCore
import Testing
@testable import GuardKit

@Suite struct EventKindTests {
    @Test func theEventItselfSaysWhatItPresses() {
        #expect(CGEvent.leftDown.kind == .press(.left))
        #expect(CGEvent.leftUp.kind == .release(.left))
        #expect(CGEvent.key(7, isDown: true).kind == .press(.key(code: 7, flags: 0)))
        #expect(CGEvent.key(7, isDown: false).kind == .release(.key(code: 7, flags: 0)))
        #expect(CGEvent.key(56, isDown: true).kind == .press(.shift))
        #expect(CGEvent.key(56, isDown: false).kind == .release(.shift))
        #expect(CGEvent.drag.kind == .move)
    }

    @Test func onlyAPrivateSourceLeavesTheHardwareAlone() {
        #expect(CGEvent.move.isFromPrivateSource)
        for state in [CGEventSourceStateID.hidSystemState, .combinedSessionState] {
            #expect(!CGEvent.mouse(.mouseMoved, from: state).isFromPrivateSource)
        }
    }
}
