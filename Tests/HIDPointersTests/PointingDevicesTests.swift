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

private func refusal(_ name: DeviceName, _ all: [HIDInterface]) -> SeizeRefusal? {
    do throws(SeizeRefusal) {
        _ = try SeizePolicy.interfaces(of: name, among: all)
        return nil
    } catch { return error }
}

struct SeizePolicyTests {
    @Test func onlyTheMouseInterfaceOfAReceiverIsTaken() throws {
        let all = [trackpad, builtInKeyboard, wiredMouse] + receiverInterfaces()
        #expect(try SeizePolicy.interfaces(of: receiver, among: all).map(\.registryID) == [11])
        #expect(SeizePolicy.deviceCount(all) == 3)
    }

    @Test func keyboardIsRefusedAlsoWhenItsInterfaceIsAMouseToo() {
        let keyboard = HIDInterface(registryID: 40, name: mouse, location: 8, usages: [Usage(1, 6)])
        #expect(refusal(mouse, [trackpad, keyboard]) == .keyboard)
        #expect(refusal(combined, [trackpad, combinedMouse]) == .keyboard)
    }

    @Test func trackpadIsRefused() {
        #expect(refusal(trackpad.name, [trackpad, wiredMouse]) == .trackpad)
        let builtIn = HIDInterface(registryID: 41, name: combined, location: 3, usages: mousePair, isBuiltIn: true)
        #expect(refusal(combined, [builtIn, wiredMouse]) == .trackpad)
    }

    @Test func onlyPointingDeviceIsRefused() {
        #expect(refusal(mouse, [wiredMouse, builtInKeyboard]) == .onlyPointingDevice)
        #expect(refusal(receiver, receiverInterfaces()) == .onlyPointingDevice, "its own touchpad interface is no other device")
        #expect(refusal(mouse, [wiredMouse, combinedMouse]) == .onlyPointingDevice, "it may come without a mouse")
        let virtual = HIDInterface(registryID: 42, name: receiver, location: 4, usages: mousePair, isVirtual: true)
        #expect(refusal(mouse, [wiredMouse, virtual]) == .onlyPointingDevice)
        #expect(refusal(mouse, [wiredMouse, trackpad]) == nil)
    }

    @Test func nameThatFitsTwoDevicesOrNoneIsRefused() {
        #expect(refusal(receiver, [trackpad] + receiverInterfaces() + receiverInterfaces(location: 50, from: 60)) == .severalMatch)
        #expect(refusal(receiver, [trackpad, wiredMouse]) == .notAttached)
        let twins = [70, 71].map { HIDInterface(registryID: $0, name: mouse, location: 0, usages: mousePair) }
        #expect(refusal(mouse, [trackpad] + twins) == .severalMatch, "without a location they are not known to be one")
    }

    /// The last guard: even a caller that skips the policy cannot open anything but a pointer.
    @MainActor @Test func readerOpensNothingButPointers() {
        for interface in [builtInKeyboard, trackpad, combinedMouse] {
            #expect(throws: PointerReader.Failure.notAPointer) {
                _ = try PointerReader([wiredMouse, interface], seize: true) { _ in }
            }
        }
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
