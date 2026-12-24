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

    /// `keyedPointer`: a mouse interface that also sends media or sleep keys, as that of many receivers.
    enum Kind { case pointer, keyedPointer, trackpad, keyboard, other }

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
        guard points else { return .other }
        return usages.contains { $0.page == 0x0C || $0 == Usage(1, 0x80) } ? .keyedPointer : .pointer
    }

    /// Whether its movement may be listened to. That is no permission to seize it.
    public var isMouse: Bool { kind == .pointer || kind == .keyedPointer }

    /// What tells one attached device from another. Without a location, interfaces are never joined.
    fileprivate var device: [Int] {
        location == 0 ? [Int(truncatingIfNeeded: registryID)] : [name.vendor, name.product, location]
    }
}

public enum SeizeRefusal: String, Error, Hashable, Sendable {
    case notAttached, keyboard, hasKeys, trackpad, notAPointer, severalMatch
    /// No other mouse was named, or the named one was not seen to move, or it is gone.
    case noOtherMouse
}

/// Which interfaces may be taken from the system. Everything that opens a device asks here first.
public enum SeizePolicy {
    /// The mouse interfaces of the named device, or why none of them may be seized. `staying` is the mouse
    /// that the person keeps, and `moved` holds the interfaces that were seen to move. Being attached proves
    /// nothing: a receiver may have no mouse, and a trackpad may lie under a closed lid.
    public static func interfaces(
        of name: DeviceName, staying: DeviceName?, moved: Set<UInt64>, among all: [HIDInterface]
    ) throws(SeizeRefusal) -> [HIDInterface] {
        let own = all.filter { $0.name == name && !$0.isVirtual }
        guard !own.isEmpty else { throw .notAttached }
        guard !own.contains(where: { $0.kind == .keyedPointer }) else { throw .hasKeys }
        let pointers = own.filter { $0.kind == .pointer }
        guard let first = pointers.first else {
            if own.contains(where: { $0.kind == .keyboard }) { throw .keyboard }
            throw own.contains { $0.kind == .trackpad } ? .trackpad : .notAPointer
        }
        guard pointers.allSatisfy({ $0.device == first.device }) else { throw .severalMatch }
        guard let staying, staying != name else { throw .noOtherMouse }
        _ = try stayingInterfaces(of: staying, moved: moved, among: all)
        return pointers
    }

    /// The interfaces of the mouse that stays, while it is attached and was seen to move.
    public static func stayingInterfaces(
        of name: DeviceName, moved: Set<UInt64>, among all: [HIDInterface]
    ) throws(SeizeRefusal) -> [HIDInterface] {
        let proven = all.filter { $0.name == name && $0.isMouse && !$0.isVirtual && moved.contains($0.registryID) }
        guard !proven.isEmpty else { throw .noOtherMouse }
        return proven
    }

    /// How many attached mice were seen to move.
    public static func deviceCount(moved: Set<UInt64>, among all: [HIDInterface]) -> Int {
        Set(all.filter { $0.isMouse && !$0.isVirtual && moved.contains($0.registryID) }.map(\.device)).count
    }
}

/// Which interfaces were seen to move. It is worth something only for a while, and only until the Mac is
/// started again. An interface that is plugged in again has another number, so it is not covered.
public struct MovementProof: Codable, Sendable {
    private let boot: String
    private let madeAt: Double
    private let interfaces: Set<UInt64>

    public init(interfaces: Set<UInt64>) {
        self.init(interfaces: interfaces, boot: Self.currentBoot, madeAt: Self.uptime)
    }

    init(interfaces: Set<UInt64>, boot: String, madeAt: Double) {
        self.interfaces = interfaces
        self.boot = boot
        self.madeAt = madeAt
    }

    public func interfaces(within seconds: Double) -> Set<UInt64> {
        interfaces(within: seconds, boot: Self.currentBoot, now: Self.uptime)
    }

    func interfaces(within seconds: Double, boot: String, now: Double) -> Set<UInt64> {
        !boot.isEmpty && boot == self.boot && (madeAt...(madeAt + seconds)).contains(now) ? interfaces : []
    }

    /// Goes on while the Mac sleeps.
    private static var uptime: Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    private static var currentBoot: String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return "" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}

public enum Lid {
    /// Nil for a Mac without a lid.
    public static var isClosed: Bool? {
        let service = root
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
    }

    /// Announces every change of the lid. The caller releases it.
    fileprivate static var root: io_service_t {
        IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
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

/// Reports that a device was attached or removed, or that the lid may have moved. It opens no device.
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
        let power = Lid.root
        defer { IOObjectRelease(power) }
        var notifier: io_object_t = 0
        let added = IOServiceAddInterestNotification(port, power, kIOGeneralInterest, { context, _, _, _ in
            guard let context else { return }
            let changes = Unmanaged<DeviceChanges>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { changes.onChange() }
        }, Unmanaged.passUnretained(self).toOpaque(), &notifier)
        if added == KERN_SUCCESS { iterators.append(notifier) }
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
