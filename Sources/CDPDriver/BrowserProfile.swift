import Dispatch
import Foundation
import Synchronization

/// The profile of the browser that belongs to this app. It is never a profile the person uses.
public struct BrowserProfile: Hashable, Sendable {
    public let directory: URL

    /// Nil for a directory in or around the data of an installed browser.
    public init?(directory: URL) {
        let foreign = ["Google", "Chromium", "Microsoft Edge", "BraveSoftware", "Arc", "Vivaldi", "com.operasoftware.Opera"]
        let own = Self.components(directory)
        let isForeign = foreign.contains { name in
            let other = Self.components(.applicationSupportDirectory.appending(path: name))
            return own.starts(with: other) || other.starts(with: own)
        }
        guard directory.isFileURL, !isForeign else { return nil }
        self.directory = directory
    }

    private init(own name: String) { directory = .applicationSupportDirectory.appending(path: name) }

    public static let standard = BrowserProfile(own: "Polypointer/Browser")

    /// Compared without case and with links resolved, as the file system of a Mac does.
    private static func components(_ url: URL) -> [String] {
        url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.map { $0.lowercased() }
    }

    /// Nothing protects the cookies in it but the permissions of the directory, so no backup gets a copy.
    func create() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var directory = directory
        try directory.setResourceValues(values)
    }

    /// Chrome reads its settings when it starts, so call this before. Other settings stay as they are.
    func turnOffPasswordSaving() throws {
        let folder = directory.appending(path: "Default")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appending(path: "Preferences")
        // Chrome starts afresh from a file it cannot read, and so does this.
        let read = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        var settings = read ?? [:]
        var profile = settings["profile"] as? [String: Any] ?? [:]
        profile["password_manager_enabled"] = false
        settings["profile"] = profile
        settings["credentials_enable_service"] = false
        try JSONSerialization.data(withJSONObject: settings).write(to: file, options: .atomic)
    }

    /// Chrome keeps a link named SingletonLock that points to "<host>-<pid>" while it uses a profile.
    var owner: Int32? {
        let link = directory.appending(path: "SingletonLock").path(percentEncoded: false)
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link) else { return nil }
        return target.split(separator: "-").last.flatMap { Int32($0) }
    }

    private var endpointFile: URL { directory.appending(path: BrowserEndpoint.fileName) }

    /// Left behind by a crash, the file names a port that may be someone else's by now.
    func removeOldEndpoint() throws {
        do {
            try FileManager.default.removeItem(at: endpointFile)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    /// Yields after every change of the file in which Chrome writes its port, until the consumer stops.
    func endpointChanges() throws -> AsyncStream<Void> {
        let (changes, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let queue = DispatchQueue(label: "polypointer.browser-profile")
        let folder = try Self.source(for: directory, on: queue)
        let file = SourceBox()
        folder.setEventHandler { [endpointFile] in
            // Creating the file changes the directory, writing into it changes only the file.
            file.fill {
                guard let created = try? Self.source(for: endpointFile, on: queue) else { return nil }
                created.setEventHandler { continuation.yield() }
                created.activate()
                return created
            }
            continuation.yield()
        }
        continuation.onTermination = { _ in
            folder.cancel()
            file.cancel()
        }
        folder.activate()
        return changes
    }

    private static func source(for url: URL, on queue: DispatchQueue) throws -> any DispatchSourceFileSystemObject {
        let descriptor = Darwin.open(url.path(percentEncoded: false), O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .extend, .rename, .delete], queue: queue
        )
        source.setCancelHandler { Darwin.close(descriptor) }
        return source
    }
}

/// Holds at most one event source, and none after `cancel`.
private final class SourceBox: Sendable {
    private struct State {
        var source: (any DispatchSourceFileSystemObject)?
        var isCancelled = false
    }

    private let state = Mutex(State())

    func fill(_ make: () -> (any DispatchSourceFileSystemObject)?) {
        state.withLock { if $0.source == nil, !$0.isCancelled { $0.source = make() } }
    }

    func cancel() {
        state.withLock { state in
            state.isCancelled = true
            state.source?.cancel()
            state.source = nil
        }
    }
}
