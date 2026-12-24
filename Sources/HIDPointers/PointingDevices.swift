import Foundation
import IOKit
import IOKit.hid

/// `<vendor>:<product>` in four hexadecimal digits each, as in `POLY_SEIZE_DEVICE`.
public struct DeviceName: Hashable, Sendable, CustomStringConvertible {
    public let vendor: Int
    public let product: Int

    public init(vendor: Int, product: Int) {
        self.vendor = vendor
        self.product = product
    }

    public init?(_ text: String) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.count == 4 && $0.allSatisfy(\.isHexDigit) }),
              let vendor = Int(parts[0], radix: 16), let product = Int(parts[1], radix: 16)
        else { return nil }
        self.init(vendor: vendor, product: product)
    }

    public var description: String { String(format: "%04x:%04x", vendor, product) }
}

/// One interface of a device. A receiver has several, for example a keyboard and a mouse, and each is
/// judged alone.
public struct HIDInterface: Hashable, Sendable {
    public struct Usage: Hashable, Sendable {
        public let page: Int
        public let id: Int

        public init(_ page: Int, _ id: Int) {
            self.page = page
            self.id = id
        }
    }

    enum Kind { case pointer, trackpad, keyboard, other }

    /// Identifies the device to a reader of the code only; a device that is plugged in again gets another.
    public let registryID: UInt64
    public let name: DeviceName
    /// Zero when the system names none.
    let location: Int
    let usages: Set<Usage>
    let isBuiltIn: Bool
    let isVirtual: Bool

    public init(
        registryID: UInt64, name: DeviceName, location: Int, usages: Set<Usage>, isBuiltIn: Bool = false,
        isVirtual: Bool = false
    ) {
        self.registryID = registryID
        self.name = name
        self.location = location
        self.usages = usages
        self.isBuiltIn = isBuiltIn
        self.isVirtual = isVirtual
    }

    /// A mouse interface that can also send keys is a keyboard, and one that reports touches is a trackpad.
    var kind: Kind {
        let keyboard = [Usage(1, 6), Usage(1, 7)], pointer = [Usage(1, 1), Usage(1, 2)]
        if !usages.isDisjoint(with: keyboard) { return .keyboard }
        let points = !usages.isDisjoint(with: pointer)
        if usages.contains(Usage(0x0D, 5)) || points && (isBuiltIn || usages.contains { $0.page == 0x0D }) {
            return .trackpad
        }
        return points ? .pointer : .other
    }

    /// What tells one attached device from another. Without a location, interfaces are never joined.
    fileprivate var device: [Int] {
        location == 0 ? [Int(truncatingIfNeeded: registryID)] : [name.vendor, name.product, location]
    }
}

public enum SeizeRefusal: String, Error, Hashable, Sendable {
    case notAttached, keyboard, trackpad, notAPointer, severalMatch, onlyPointingDevice
}

/// Which interfaces may be taken from the system. Everything that opens a device asks here first.
public enum SeizePolicy {
    /// The pointing interfaces of the named device, or why none of them may be seized.
    public static func interfaces(of name: DeviceName, among all: [HIDInterface]) throws(SeizeRefusal) -> [HIDInterface] {
        let own = all.filter { $0.name == name && !$0.isVirtual }
        guard !own.isEmpty else { throw .notAttached }
        let pointers = own.filter { $0.kind == .pointer }
        guard let first = pointers.first else {
            if own.contains(where: { $0.kind == .keyboard }) { throw .keyboard }
            throw own.contains { $0.kind == .trackpad } ? .trackpad : .notAPointer
        }
        guard pointers.allSatisfy({ $0.device == first.device }) else { throw .severalMatch }
        guard pointingDevices(all).contains(where: { $0 != first.device }) else { throw .onlyPointingDevice }
        return pointers
    }

    /// How many devices the person can point with. A mouse interface that also sends keys may belong to
    /// a device without a mouse, so it does not count.
    public static func deviceCount(_ all: [HIDInterface]) -> Int { pointingDevices(all).count }

    private static func pointingDevices(_ all: [HIDInterface]) -> Set<[Int]> {
        Set(all.filter { !$0.isVirtual && ($0.kind == .pointer || $0.kind == .trackpad) }.map(\.device))
    }
}

extension HIDInterface {
    /// Every attached interface, from the properties in the I/O registry. This opens no device and reads
    /// no serial number.
    public static func attached() -> [HIDInterface] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [HIDInterface] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let interface = HIDInterface(service) { found.append(interface) }
        }
        return found
    }

    private init?(_ service: io_service_t) {
        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS else { return nil }
        let pairs = property(kIOHIDDeviceUsagePairsKey) as? [[String: Int]] ?? []
        self.init(
            registryID: id,
            name: DeviceName(
                vendor: property(kIOHIDVendorIDKey) as? Int ?? 0, product: property(kIOHIDProductIDKey) as? Int ?? 0),
            location: property(kIOHIDLocationIDKey) as? Int ?? 0,
            usages: Set(pairs.compactMap { pair in
                guard let page = pair[kIOHIDDeviceUsagePageKey], let id = pair[kIOHIDDeviceUsageKey] else { return nil }
                return Usage(page, id)
            }),
            isBuiltIn: property(kIOHIDBuiltInKey) as? Bool ?? false,
            isVirtual: property("HIDVirtualDevice") as? Bool ?? false)
    }
}

/// Reports that a device was attached or removed. It opens none.
@MainActor
public final class DeviceChanges {
    private let port: IONotificationPortRef
    private var iterators: [io_iterator_t] = []
    private let onChange: @MainActor () -> Void

    public init(_ onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        port = IONotificationPortCreate(kIOMainPortDefault)
        IONotificationPortSetDispatchQueue(port, .main)
        for kind in [kIOMatchedNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let added = IOServiceAddMatchingNotification(
                port, kind, IOServiceMatching(kIOHIDDeviceKey),
                { context, iterator in
                    DeviceChanges.drain(iterator)
                    guard let context else { return }
                    let changes = Unmanaged<DeviceChanges>.fromOpaque(context).takeUnretainedValue()
                    MainActor.assumeIsolated { changes.onChange() }
                }, Unmanaged.passUnretained(self).toOpaque(), &iterator)
            guard added == KERN_SUCCESS else { continue }
            Self.drain(iterator)
            iterators.append(iterator)
        }
    }

    /// Call it before the last reference goes.
    public func stop() {
        iterators.forEach { IOObjectRelease($0) }
        iterators = []
        IONotificationPortDestroy(port)
    }

    /// A notification is armed again only when its iterator is empty.
    private nonisolated static func drain(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
    }
}
