import Darwin
import Foundation
import Testing
@testable import MCPHost

struct OwnParentTests {
    private static let parent = PeerToken(words: Array(1...8))
    /// The same process after an `exec`.
    private static let successor = PeerToken(words: Array(1...7) + [99])

    private func refusal(
        parents: [PeerToken?] = [parent, parent], isOwn: Bool = true, ends: [PeerToken?] = [parent, parent],
        answer: Data? = Data("order".utf8)
    ) -> OwnParent.Refusal? {
        var parents = parents, ends = ends
        do throws(OwnParent.Refusal) {
            _ = try OwnParent.order(
                parent: { parents.removeFirst() }, isOwnProgram: { _ in isOwn }, otherEnd: { ends.removeFirst() },
                ask: { answer })
            return nil
        } catch { return error }
    }

    @Test func provenParentIsObeyed() {
        #expect(refusal() == nil)
    }

    @Test func childWithoutAProvenParentIsRefused() {
        #expect(refusal(parents: [nil]) == .noParent, "started through LaunchServices")
        #expect(refusal(isOwn: false) == .otherProgram)
        #expect(refusal(ends: [nil]) == .otherEnd, "a plain pipe")
        #expect(refusal(ends: [Self.successor]) == .otherEnd, "another process holds the socket")
        #expect(refusal(answer: nil) == .noAnswer)
    }

    @Test func parentThatChangesMeanwhileIsRefused() {
        #expect(refusal(ends: [Self.parent, Self.successor]) == .otherEnd, "another process answered")
        #expect(refusal(parents: [Self.parent, Self.successor]) == .noParent, "it became another program")
        #expect(refusal(parents: [Self.parent, nil]) == .noParent)
    }

    private func withSockets(_ body: (Int32, Int32) throws -> Void) throws {
        var ends: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        defer { ends.forEach { close($0) } }
        try body(ends[0], ends[1])
    }

    /// The kernel names the same process in the same way for a socket and for a process identifier.
    @Test func socketNamesTheProcessAtItsOtherEnd() throws {
        try withSockets { near, _ in
            let other = try #require(PeerToken(socket: near))
            #expect(other == PeerToken(process: getpid()))
        }
        let pipe = Pipe()
        #expect(PeerToken(socket: pipe.fileHandleForReading.fileDescriptor) == nil)
    }

    @Test func onlyThisProcessAtTheOtherEndIsGivenAnOrder() throws {
        try withSockets { near, _ in
            let own = try #require(PeerToken(process: getpid()))
            #expect(OwnParent.isOwnProgram(getpid(), at: near) == OwnParent.isOwnProgram(own))
            #expect(!OwnParent.isOwnProgram(getppid(), at: near))
        }
        let pipe = Pipe()
        #expect(!OwnParent.isOwnProgram(getpid(), at: pipe.fileHandleForReading.fileDescriptor))
        #expect(throws: OwnParent.Refusal.noParent) { try OwnParent.orderFromOtherEnd(of: pipe.fileHandleForReading.fileDescriptor) }
    }

    @Test func orderArrivesOnlyWithTheRightAnswer() throws {
        try withSockets { near, far in
            let given = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                _ = OwnParent.give(Data(#"{"a":1}"#.utf8), over: far)
                given.signal()
            }
            #expect(OwnParent.ask(near) == Data(#"{"a":1}"#.utf8))
            given.wait()
        }
        try withSockets { near, far in
            let early = Array("0000 written before the question\n".utf8)
            #expect(write(far, early, early.count) == early.count)
            #expect(OwnParent.ask(near) == nil)
        }
        try withSockets { near, far in
            shutdown(far, SHUT_RDWR)
            #expect(OwnParent.ask(near) == nil)
        }
    }

    /// The tests run under another program, so this is a real refusal.
    @Test func realParentOfAnotherProgramIsRefused() throws {
        let own = try #require(PeerToken(process: getpid()))
        #expect(OwnParent.isOwnProgram(own))
        try withSockets { near, _ in
            #expect(throws: OwnParent.Refusal.self) { _ = try OwnParent.order(over: near) }
        }
    }
}
