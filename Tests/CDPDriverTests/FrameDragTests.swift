import Foundation
import Network
import SeatCore
import Testing
@testable import CDPDriver

/// Drags between a page and a frame in it, in a real browser. See `HeadlessTests` for how to run them.
/// They show how drags end, not that they work in a covered window.
@Suite(.serialized, .enabled(if: headlessShell != nil))
struct FrameDragTests {
    /// Serves one page on the loopback interface, which is another site than a page from a file.
    private static func serve(_ html: String) async throws -> (listener: NWListener, port: UInt16) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { _, _, _, _ in
                let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n"
                connection.send(
                    content: Data((head + html).utf8), isComplete: true, completion: .contentProcessed { _ in connection.cancel() }
                )
            }
        }
        let (states, state) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { state.yield($0) }
        listener.start(queue: .global())
        let port = try await within { () -> UInt16? in
            for await now in states where now == .ready { return listener.port?.rawValue }
            return nil
        }
        return (listener, try #require(port))
    }

    /// A card, a place to drop it, and a note of every drop and every end of a drag.
    private static func parts(note: String) -> String {
        """
        <style>#card,#zone{position:absolute;left:20px}#card{top:20px;width:100px;height:60px}#zone{top:120px;width:200px;height:100px}</style>
        <div id=card draggable=true>card</div><div id=zone>zone</div><script>const note=\(note);
        card.ondragstart=e=>e.dataTransfer.setData('text/plain','x');card.ondragend=()=>note('end');
        zone.ondragover=e=>e.preventDefault();zone.ondrop=e=>{e.preventDefault();note('drop')};
        if(parent!==window){onmessage=()=>note('pong');onmousedown=()=>note('press')}</script>
        """
    }

    @Test(arguments: [true, false], [true, false])
    func everyDragEndsOnceSoThatAnotherCanBegin(isOtherSite: Bool, isIntoFrame: Bool) async throws {
        let inner = Self.parts(note: "what=>parent.postMessage(what,'*')")
        let (listener, port) = try await Self.serve(inner)
        defer { listener.cancel() }
        let source = isOtherSite ? "src='http://127.0.0.1:\(port)/'" : "srcdoc=\"\(inner)\""
        let html = """
            <!doctype html><meta charset=utf-8><title>Frames</title><p id=out style="position:absolute;top:400px"></p><script>
            const seen={drop:0,end:0,pong:0,press:0};
            const count=what=>{seen[what]++;out.textContent='drops '+seen.drop+' ends '+seen.end+' pongs '+seen.pong+'.'};
            onmessage=e=>count(e.data)</script>\(Self.parts(note: "count"))
            <iframe id=fr \(source) onload="document.body.append('ready')"
            style="position:absolute;left:300px;top:0;width:300px;height:300px;border:0"></iframe>
            """
        let live = try await HeadlessTests.Live(html: html, verdicts: Fixture.allGo, switches: ["--site-per-process"])
        do {
            func point(_ x: Double, _ y: Double, inFrame: Bool) -> Target { .point(WindowPoint(x: inFrame ? x + 300 : x, y: y)) }
            let from = point(70, 50, inFrame: !isIntoFrame), to = point(120, 170, inFrame: isIntoFrame)
            // A new frame gets the pointer only once the browser has drawn it.
            var tries = 0
            while try await live.page("seen.press") == "0" {
                tries += 1
                try #require(tries < 100, "the frame never gets the pointer")
                _ = try await live.perform(.click(point(250, 250, inFrame: true), expect: Condition(.textPresent, text: "drops 0 ")))
            }
            // Event 7 is the drop.
            let stopped = try await live.perform(
                .drag(from: from, to: to, kind: .html5), validity: FakeValidity { $0 >= 7 ? .stopped : nil }
            )
            #expect(stopped.error == .stopped)
            for number in 1...2 {
                let expect = Condition(.textPresent, text: "drops \(number) ")
                let result = try await live.perform(.drag(from: from, to: to, kind: .html5, expect: expect))
                #expect(result.isVerified, "drag \(number): \(result.text)")
            }
            // The answer of the frame comes after everything it reported before.
            _ = try await live.page("fr.contentWindow.postMessage('ping','*')")
            try await live.wait(for: "pongs 1.")
            #expect(try await live.page("out.textContent") == "drops 2 ends 3 pongs 1.", "one end for each drag that began")
        } catch {
            try await live.finish()
            throw error
        }
        try await live.finish()
    }
}
