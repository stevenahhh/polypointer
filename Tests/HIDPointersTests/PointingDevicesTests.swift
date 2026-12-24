import Testing
@testable import HIDPointers

private typealias Usage = HIDInterface.Usage

private let receiver = DeviceName(vendor: 0x046D, product: 0xC548)
private let mouse = DeviceName(vendor: 0x046D, product: 0xC090)
private let combined = DeviceName(vendor: 0x1111, product: 0x0001)
private let mousePair: Set<Usage> = [Usage(1, 2), Usage(1, 1)]

private let trackpad = HIDInterface(
    registryID: 1, name: DeviceName(vendor: 0, product: 0), location: 9, usages: mousePair.union([Usage(13, 5)]))
private let builtInKeyboard = HIDInterface(
    registryID: 2, name: DeviceName(vendor: 0, product: 0), location: 9, usages: [Usage(1, 6)], isBuiltIn: true)
/// A receiver as this kind of device describes itself: keyboard, mouse, its own channel and a touchpad.
private func receiverInterfaces(location: Int = 5, from id: UInt64 = 10) -> [HIDInterface] {
    [[Usage(1, 6)], mousePair.union([Usage(12, 1), Usage(1, 128)]), [Usage(0xFF00, 1)], [Usage(13, 5)]]
        .enumerated().map { HIDInterface(registryID: id + UInt64($0), name: receiver, location: location, usages: $1) }
}
private let wiredMouse = HIDInterface(registryID: 20, name: mouse, location: 6, usages: mousePair)
private let combinedMouse = HIDInterface(
    registryID: 30, name: combined, location: 7, usages: mousePair.union([Usage(1, 6)]))

private let everything = [trackpad, builtInKeyboard, wiredMouse] + receiverInterfaces()
private let receiverMoved: Set<UInt64> = [11]

private func refusal(
    _ name: DeviceName, staying: DeviceName? = receiver, moved: Set<UInt64> = receiverMoved, _ all: [HIDInterface]
) -> SeizeRefusal? {
    do throws(SeizeRefusal) {
        _ = try SeizePolicy.interfaces(of: name, staying: staying, moved: moved, among: all)
        return nil
    } catch { return error }
}

struct SeizePolicyTests {
    @Test func onlyTheMouseInterfaceIsTakenWhileAnotherMouseWasSeenToMove() throws {
        let keys = HIDInterface(registryID: 21, name: mouse, location: 6, usages: [Usage(1, 6), Usage(12, 1)])
        let taken = try SeizePolicy.interfaces(of: mouse, staying: receiver, moved: receiverMoved, among: everything + [keys])
        #expect(taken.map(\.registryID) == [20])
    }

    /// This Mac with its lid closed, and a receiver that serves only a keyboard.
    @Test func anAttachedDeviceProvesNothing() {
        #expect(refusal(mouse, staying: trackpad.name, moved: [20], [trackpad, wiredMouse]) == .noOtherMouse)
        #expect(refusal(mouse, staying: trackpad.name, moved: [1, 20], [trackpad, wiredMouse]) == .noOtherMouse)
        #expect(refusal(mouse, moved: [20], everything) == .noOtherMouse)
        #expect(refusal(mouse, moved: [], everything) == .noOtherMouse)
        #expect(SeizePolicy.deviceCount(moved: [20], among: everything) == 1)
        #expect(SeizePolicy.deviceCount(moved: [11, 20], among: everything) == 2)
    }

    @Test func mouseThatStaysMustBeNamedAnotherAndAttached() {
        #expect(refusal(mouse, staying: nil, moved: [11, 20], everything) == .noOtherMouse)
        #expect(refusal(mouse, staying: mouse, moved: [11, 20], everything) == .noOtherMouse)
        #expect(refusal(mouse, [trackpad, wiredMouse]) == .noOtherMouse, "it was unplugged")
        #expect(refusal(mouse, [wiredMouse] + receiverInterfaces(from: 80)) == .noOtherMouse, "it was plugged in again")
    }

    @Test func deviceWithKeysIsRefused() {
        let keyboard = HIDInterface(registryID: 40, name: mouse, location: 8, usages: [Usage(1, 6)])
        #expect(refusal(mouse, [keyboard] + receiverInterfaces()) == .keyboard)
        #expect(refusal(combined, [combinedMouse] + receiverInterfaces()) == .keyboard)
        #expect(refusal(receiver, staying: mouse, moved: [11, 20], everything) == .hasKeys)
        for key in [Usage(12, 1), Usage(1, 128)] {
            let extra = HIDInterface(registryID: 22, name: mouse, location: 6, usages: mousePair.union([key]))
            #expect(refusal(mouse, everything + [extra]) == .hasKeys, "one mouse interface with keys is enough")
        }
    }

    @Test func trackpadIsRefused() {
        #expect(refusal(trackpad.name, [trackpad] + receiverInterfaces()) == .trackpad)
        let builtIn = HIDInterface(registryID: 41, name: combined, location: 3, usages: mousePair, isBuiltIn: true)
        #expect(refusal(combined, [builtIn] + receiverInterfaces()) == .trackpad)
    }

    @Test func nameThatFitsTwoDevicesOrNoneIsRefused() {
        let twins = [70, 71].map { HIDInterface(registryID: $0, name: mouse, location: 0, usages: mousePair) }
        #expect(refusal(mouse, twins + receiverInterfaces()) == .severalMatch, "without a location they are not known to be one")
        #expect(refusal(mouse, receiverInterfaces()) == .notAttached)
    }

    /// The last guard: even a caller that skips the policy cannot seize anything but a mouse without keys.
    @MainActor @Test func readerSeizesNothingButMiceWithoutKeys() {
        let keyed = receiverInterfaces()[1]
        for (interface, seize) in [(builtInKeyboard, true), (trackpad, true), (combinedMouse, true), (keyed, true),
                                   (builtInKeyboard, false), (trackpad, false), (combinedMouse, false)] {
            #expect(throws: PointerReader.Failure.notAPointer) { _ = try PointerReader([interface], seize: seize, whileAllowed: { true }) { _ in } }
        }
    }

    @MainActor @Test(arguments: [true, false]) func readerOpensNothingThatIsNotAllowed(seize: Bool) {
        #expect(throws: PointerReader.Failure.notAllowed) {
            _ = try PointerReader([wiredMouse], seize: seize, whileAllowed: { false }) { _ in }
        }
    }

    @Test func proofEndsWithTimeAndWithTheBoot() {
        let proof = MovementProof(interfaces: [7], boot: "a", madeAt: 100)
        #expect(proof.interfaces(within: 60, boot: "a", now: 160) == [7])
        #expect(proof.interfaces(within: 60, boot: "a", now: 160.1).isEmpty)
        #expect(proof.interfaces(within: 60, boot: "a", now: 99).isEmpty)
        #expect(proof.interfaces(within: 60, boot: "b", now: 101).isEmpty)
        #expect(MovementProof(interfaces: [7], boot: "", madeAt: 100).interfaces(within: 60, boot: "", now: 101).isEmpty)
        #expect(MovementProof(interfaces: [7]).interfaces(within: 60) == [7], "this Mac names its boot")
    }

    @Test(arguments: ["046d:c548", "046D:C548"]) func nameIsRead(_ text: String) throws {
        #expect(try #require(DeviceName(text)) == receiver)
        #expect(receiver.description == "046d:c548")
    }

    @Test(arguments: ["", "046d", "46d:c548", "046d:c548:1", "0x46:c548", "046d:c54g", "046d:+548", " 046d:c548"])
    func malformedNameIsRefused(_ text: String) {
        #expect(DeviceName(text) == nil)
    }
}
