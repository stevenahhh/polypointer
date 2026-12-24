import Foundation
import IOKit.hid

/// Reads the movement of pointing interfaces, and takes them from the system when asked to seize them.
/// It asks the system for movement only, so it learns of no key and no button.
@MainActor
public final class PointerReader {
    public enum Event: Sendable {
        case moved(HIDInterface, by: Int)
        case removed
    }

    public enum Failure: Error, Hashable, Sendable {
        /// Not a mouse, or a mouse with keys that was to be seized. It is never opened.
        case notAPointer
        /// What allows it, such as a window that the person sees, is missing.
        case notAllowed
        case gone
        /// The answer of the system.
        case refused(IOReturn)
    }

    private final class Source {
        let device: IOHIDDevice
        let interface: HIDInterface
        let onEvent: @MainActor (Event) -> Void

        init(_ device: IOHIDDevice, _ interface: HIDInterface, _ onEvent: @escaping @MainActor (Event) -> Void) {
            self.device = device
            self.interface = interface
            self.onEvent = onEvent
        }
    }

    private var sources: [Source] = []
    private let options: IOOptionBits
    private let allowed: @MainActor () -> Bool

    /// For seizing, take the interfaces from `SeizePolicy`. All are opened, or none stays open. `allowed` is
    /// asked right before each one is opened.
    public init(
        _ interfaces: [HIDInterface], seize: Bool, whileAllowed allowed: @escaping @MainActor () -> Bool,
        onEvent: @escaping @MainActor (Event) -> Void
    ) throws(Failure) {
        self.allowed = allowed
        options = IOOptionBits(seize ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone)
        guard interfaces.allSatisfy({ seize ? $0.kind == .pointer : $0.isMouse }) else { throw .notAPointer }
        for interface in interfaces {
            do throws(Failure) {
                try open(interface, onEvent)
            } catch {
                close()
                throw error
            }
        }
    }

    private func open(_ interface: HIDInterface, _ onEvent: @escaping @MainActor (Event) -> Void) throws(Failure) {
        guard allowed() else { throw .notAllowed }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(interface.registryID))
        guard service != 0 else { throw .gone }
        defer { IOObjectRelease(service) }
        guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { throw .gone }
        let source = Source(device, interface, onEvent)
        let context = Unmanaged.passUnretained(source).toOpaque()
        let axes = [kHIDUsage_GD_X, kHIDUsage_GD_Y].map {
            [kIOHIDElementUsagePageKey: kHIDPage_GenericDesktop, kIOHIDElementUsageKey: $0]
        }
        IOHIDDeviceSetInputValueMatchingMultiple(device, axes as CFArray)
        IOHIDDeviceRegisterInputValueCallback(device, { context, _, _, value in
            guard let context else { return }
            let source = Unmanaged<Source>.fromOpaque(context).takeUnretainedValue()
            let distance = abs(IOHIDValueGetIntegerValue(value))
            guard distance > 0 else { return }
            MainActor.assumeIsolated { source.onEvent(.moved(source.interface, by: distance)) }
        }, context)
        IOHIDDeviceRegisterRemovalCallback(device, { context, _, _ in
            guard let context else { return }
            let source = Unmanaged<Source>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { source.onEvent(.removed) }
        }, context)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        sources.append(source)
        guard allowed() else { throw .notAllowed }
        let result = IOHIDDeviceOpen(device, options)
        guard result == kIOReturnSuccess else { throw .refused(result) }
    }

    /// Gives the devices back. Call it before the last reference goes.
    public func close() {
        for source in sources {
            IOHIDDeviceRegisterInputValueCallback(source.device, nil, nil)
            IOHIDDeviceRegisterRemovalCallback(source.device, nil, nil)
            IOHIDDeviceUnscheduleFromRunLoop(source.device, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDDeviceClose(source.device, options)
        }
        sources = []
    }
}
