import Foundation
import Network

/// Serves the test pages on the loopback interface. A frame from `localhost` is another site than the
/// page from 127.0.0.1, so the browser puts it into another process.
@MainActor
final class BrowserPages {
    enum Frame: String {
        case none, sameSite, crossOrigin
    }

    /// Where the pointer goes, in CSS pixels of the page. The frame lies at `frameOrigin`.
    enum Spot {
        static let card = CGPoint(x: 70, y: 50)
        static let zone = CGPoint(x: 120, y: 180)
        static let frameOrigin = CGPoint(x: 280, y: 0)

        static func inFrame(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x + frameOrigin.x, y: point.y + frameOrigin.y)
        }
    }

    private let listener: NWListener
    private let port: UInt16

    static func start() async throws -> BrowserPages {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { Self.serve($0) }
        let port: UInt16? = await withCheckedContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.resume(returning: listener.port?.rawValue)
                case .failed, .cancelled: continuation.resume(returning: nil)
                default: return
                }
                listener.stateUpdateHandler = nil
            }
            listener.start(queue: .main)
        }
        guard let port else { throw BrowserProbeError.unexpected("the page server did not start") }
        return BrowserPages(listener: listener, port: port)
    }

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    func url(frame: Frame, acceptsDrops: Bool) -> String {
        "http://127.0.0.1:\(port)/\(frame.rawValue)/\(acceptsDrops ? "drop-target" : "no-drop-target")"
    }

    private nonisolated static func serve(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
            let words = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ", maxSplits: 2)
            let parts = words.count > 1 ? words[1].split(separator: "/").map(String.init) : []
            let page = parts.count == 2 ? html(frame: parts[0], acceptsDrops: parts[1] == "drop-target") : nil
            let body = Data((page ?? "not found").utf8)
            let head = "HTTP/1.1 \(page == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: text/html; charset=utf-8\r\n"
                + "Content-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    /// A page with a card, a drop zone and, if asked for, a frame that has both as well. `inner` is the
    /// page in that frame; it reports to the page around it.
    ///
    /// The page offers `reset(payload)`, `dropped()`, `ended()` and `seen()`. It records only what the browser itself
    /// dispatched (`isTrusted`) apart from what a script could have made up.
    private nonisolated static func html(frame: String, acceptsDrops: Bool) -> String {
        let target = acceptsDrops ? "drop-target" : "no-drop-target"
        let source = switch frame {
        case Frame.sameSite.rawValue: "'/inner/\(target)'"
        case Frame.crossOrigin.rawValue: "'http://localhost:' + location.port + '/inner/\(target)'"
        default: "null"
        }
        return """
            <!doctype html><title>Polypointer browser gate</title>
            <style>body{margin:0}div,iframe{position:absolute;box-sizing:border-box;border:0}
            #card{left:20px;top:20px;width:100px;height:60px;background:#7ad}
            #zone{left:20px;top:120px;width:200px;height:120px;background:#ddd}
            iframe{left:\(Int(Spot.frameOrigin.x))px;top:\(Int(Spot.frameOrigin.y))px;width:300px;height:300px}</style>
            <div id=card draggable=true>card</div><div id=zone>zone</div>
            <script>
            const isInner = parent !== window, source = \(source);
            let payload = '', drops = [], ends = 0, waiting = null, ending = null, ready = null, frame = null;
            const note = (what) => {
              if (isInner) return parent.postMessage(what, '*');
              if (what.drop) { drops.push(what.drop); waiting?.(); }
              if (what.end) { ends += 1; ending?.(); }
              if (what.ready) ready?.();
            };
            card.ondragstart = (e) => e.dataTransfer.setData('text/plain', payload);
            card.ondragend = () => note({end: true});
            if (\(acceptsDrops)) zone.ondragover = (e) => e.preventDefault();
            zone.ondrop = (e) => {
              e.preventDefault();
              note({drop: {trusted: e.isTrusted, data: e.dataTransfer.getData('text/plain'), inner: isInner}});
            };
            addEventListener('message', (e) => {
              if (isInner && e.source === parent) { payload = e.data.payload; note({ready: true}); }
              else if (frame && e.source === frame.contentWindow) {
                note(e.data.drop ? {drop: {...e.data.drop, inner: true}} : e.data);
              }
            });
            const reset = async (text) => {
              payload = text; drops = []; ends = 0; waiting = null; ending = null;
              if (!frame) return true;
              const answered = new Promise((done) => { ready = done; });
              frame.contentWindow.postMessage({payload: text}, '*');
              await answered;
              return true;
            };
            const dropped = () => drops.length ? true : new Promise((done) => { waiting = () => done(true); });
            const ended = () => ends ? true : new Promise((done) => { ending = () => done(true); });
            const seen = () => ({drops, ends});
            const loaded = new Promise((done) => {
              if (!source) return addEventListener('load', () => done(true));
              frame = document.createElement('iframe');
              frame.onload = () => done(true);
              frame.src = source;
              document.body.append(frame);
            });
            </script>
            """
    }
}
