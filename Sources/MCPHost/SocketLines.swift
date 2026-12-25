import Darwin
import Dispatch
import Foundation
import MCP

/// Reads lines from a non-blocking socket, one each time it is asked.
actor SocketLines {
    nonisolated let descriptor: Int32
    private let limit: Int
    private var chunk = [UInt8](repeating: 0, count: 64 * 1024)
    private var buffer: [UInt8] = []
    /// Where the next line starts, and how far the buffer was searched for its end.
    private var start = 0, searched = 0
    private var closed = false
    private var readable: (any DispatchSourceRead)?
    private var released: [CheckedContinuation<Void, Never>] = []

    init(_ descriptor: Int32, limit: Int) {
        self.descriptor = descriptor
        self.limit = limit
    }

    /// Nil at the end of the input or after `close`. Throws for a line above the limit.
    func next() async throws -> Data? {
        while !closed {
            if let line = try bufferedLine() { return line }
            let count = read(descriptor, &chunk, chunk.count)
            if count > 0 {
                buffer.removeFirst(start)
                searched -= start
                start = 0
                buffer += chunk[..<count]
            } else if count == 0 {
                return nil
            } else if errno == EWOULDBLOCK {
                await waitUntilReadable()
            } else if errno != EINTR {
                throw MCPError.transportError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
            }
        }
        return nil
    }

    /// Returns once the descriptor is no longer watched, so its owner may close it.
    func close() async {
        closed = true
        guard let readable else { return }
        readable.cancel()
        await withCheckedContinuation { released.append($0) }
    }

    private func bufferedLine() throws -> Data? {
        while let end = buffer[searched...].firstIndex(of: UInt8(ascii: "\n")) {
            let line = start..<end
            start = end + 1
            searched = start
            guard line.count <= limit else { throw tooLong }
            if !line.isEmpty { return Data(buffer[line]) }
        }
        searched = buffer.count
        guard buffer.count - start <= limit else { throw tooLong }
        return nil
    }

    private var tooLong: MCPError { .internalError("Message longer than \(limit) bytes") }

    private func waitUntilReadable() async {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor)
        readable = source
        await withCheckedContinuation { continuation in
            source.setEventHandler { source.cancel() }
            source.setCancelHandler { continuation.resume() }
            source.activate()
        }
        readable = nil
        for waiter in released { waiter.resume() }
        released = []
    }
}

/// Tells when the other end of a socket ended its input or was closed, without reading from it and
/// even when unread data is left.
final class EndOfInputWatch: Sendable {
    private let source: any DispatchSourceRead

    init?(_ descriptor: Int32, _ ended: @escaping @Sendable () -> Void) {
        let queue = kqueue()
        guard queue >= 0 else { return nil }
        // EV_CLEAR reports each change once, so unread data does not keep waking this up.
        var change = kevent(
            ident: UInt(descriptor), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_CLEAR), fflags: 0, data: 0, udata: nil
        )
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else {
            close(queue)
            return nil
        }
        source = DispatchSource.makeReadSource(fileDescriptor: queue)
        source.setEventHandler {
            var event = kevent()
            var now = timespec()
            if kevent(queue, nil, 0, &event, 1, &now) > 0, event.flags & UInt16(EV_EOF) != 0 { ended() }
        }
        source.setCancelHandler { close(queue) }
        source.activate()
    }

    func cancel() { source.cancel() }
}
