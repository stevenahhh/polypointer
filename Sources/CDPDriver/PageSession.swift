import CoreGraphics
import Foundation
import SeatCore
import Synchronization

/// One document of a page, with the reader that runs beside it.
struct PageDocument: Hashable, Sendable {
    let loader: String
    /// Part of every reference this reader issues, so one from another document is recognized.
    let nonce: String
    let reader: String
}

/// The page a leased window shows, on its own connection.
final class PageSession: Sendable {
    /// Experimental commands that this browser has.
    enum Feature: Hashable, Sendable, CaseIterable {
        case interceptDrags, dispatchDrags, insertText
    }

    let target: String
    let browserWindow: Int
    let link: BrowserLink
    let connection: CDPConnection
    let session: String
    let features: Set<Feature>
    private let current = Mutex<PageDocument?>(nil)

    private init(
        target: String, browserWindow: Int, link: BrowserLink, connection: CDPConnection, session: String,
        features: Set<Feature>
    ) {
        self.target = target
        self.browserWindow = browserWindow
        self.link = link
        self.connection = connection
        self.session = session
        self.features = features
    }

    static func open(
        _ page: PageCandidate, link: BrowserLink, emulatesFocus: Bool, until deadline: Moment
    ) async throws(CDPFailure) -> PageSession {
        let connection = try await link.connect(until: deadline)
        do {
            let session = try await BrowserLink.attach(page.target, on: connection, until: deadline)
            // Without it a crash would be noticed only by commands that are never answered.
            _ = try await connection.call("Inspector.enable", session: session, until: deadline)
            let features = try await probe(connection, session, until: deadline)
            if emulatesFocus {
                // Experimental and not needed for delivery: a browser without it is still usable.
                _ = try? await connection.call(
                    "Emulation.setFocusEmulationEnabled", ["enabled": true], session: session, until: deadline
                )
            }
            return PageSession(
                target: page.target, browserWindow: page.browserWindow, link: link, connection: connection,
                session: session, features: features
            )
        } catch {
            connection.close()
            throw error
        }
    }

    /// Finds out which commands exist without any effect on the page: they are sent without their
    /// required parameters, which a browser that has them refuses in another way than one that
    /// has not.
    private static func probe(
        _ connection: CDPConnection, _ session: String, until deadline: Moment
    ) async throws(CDPFailure) -> Set<Feature> {
        var features: Set<Feature> = []
        for feature in Feature.allCases {
            let method = switch feature {
            case .interceptDrags: "Input.setInterceptDrags"
            case .dispatchDrags: "Input.dispatchDragEvent"
            case .insertText: "Input.insertText"
            }
            do {
                _ = try await connection.call(method, session: session, until: deadline)
                features.insert(feature)
            } catch .invalidParameters {
                features.insert(feature)
            } catch .unknownCommand {
                continue
            }
        }
        return features
    }

    var isLive: Bool { connection.isLive(session) }

    func send(_ method: String, _ params: JSONValue = [:]) -> CDPCall {
        connection.send(method, params, session: session)
    }

    func call(_ method: String, _ params: JSONValue = [:], until deadline: Moment) async throws(CDPFailure) -> JSONValue {
        try await connection.call(method, params, session: session, until: deadline)
    }

    /// Whether the page is still in the browser window it was bound in, which still is at `frame`.
    func isStill(at frame: CGRect, until deadline: Moment) async throws(CDPFailure) -> Bool {
        let (window, bounds) = try await BrowserLink.window(of: session, on: connection, until: deadline)
        return window == browserWindow && PageBinding.fits(bounds, frame)
    }

    // MARK: Document

    /// The document the page shows now, with its reader. A navigation gives a new one.
    func document(until deadline: Moment) async throws(CDPFailure) -> PageDocument {
        let (frame, loader) = try await mainFrame(until: deadline)
        if let known = current.withLock({ $0 }), known.loader == loader { return known }
        let world = try await call(
            "Page.createIsolatedWorld", ["frameId": .string(frame), "worldName": "polypointer"], until: deadline
        )
        guard let context = world["executionContextId"] else { throw .failed }
        let nonce = UUID().uuidString
        let made = try await call(
            "Runtime.evaluate",
            ["expression": .string("(\(PageScript.source))('\(nonce)')"), "contextId": context, "silent": true],
            until: deadline
        )
        guard made["exceptionDetails"] == nil, let reader = made["result"]?["objectId"]?.string else { throw .failed }
        // Context numbers are reused by other processes. Without a navigation since the first
        // question, the number meant the isolated world of this document.
        guard try await mainFrame(until: deadline).loader == loader else { throw .documentGone }
        return current.withLock { current in
            if let other = current, other.loader == loader { return other }
            let document = PageDocument(loader: loader, nonce: nonce, reader: reader)
            current = document
            return document
        }
    }

    func isShowing(_ document: PageDocument, until deadline: Moment) async throws(CDPFailure) -> Bool {
        try await mainFrame(until: deadline).loader == document.loader
    }

    private func mainFrame(until deadline: Moment) async throws(CDPFailure) -> (id: String, loader: String) {
        let frame = try await call("Page.getFrameTree", until: deadline)["frameTree"]?["frame"]
        guard let id = frame?["id"]?.string, let loader = frame?["loaderId"]?.string else { throw .failed }
        return (id, loader)
    }

    /// Calls a method of the reader. The object identifier is bound to its document, so this never
    /// runs in another one.
    func read(
        _ method: String, _ arguments: [JSONValue] = [], in document: PageDocument, until deadline: Moment
    ) async throws(CDPFailure) -> JSONValue {
        try await finish(startReading(method, arguments, in: document), until: deadline)
    }

    func startReading(_ method: String, _ arguments: [JSONValue], in document: PageDocument) -> CDPCall {
        send("Runtime.callFunctionOn", Self.invocation(method, arguments, document, byValue: true))
    }

    /// Without a deadline it waits until the page answers or is gone, or the task is cancelled.
    func finish(_ reading: CDPCall, until deadline: Moment?) async throws(CDPFailure) -> JSONValue {
        let answer = try await connection.answer(to: reading, until: deadline)
        guard answer["exceptionDetails"] == nil else { throw .failed }
        return answer["result"]?["value"] ?? .null
    }

    /// The protocol's handle of an element, for the commands of the DOM domain.
    func handle(of token: String, in document: PageDocument, until deadline: Moment) async throws(CDPFailure) -> String? {
        let answer = try await call(
            "Runtime.callFunctionOn", Self.invocation("element", [.string(token)], document, byValue: false), until: deadline
        )
        return answer["result"]?["objectId"]?.string
    }

    /// Ends a wait in the page that nobody listens to any more. Its answer does not matter.
    func cancelWait(_ id: String, in document: PageDocument) {
        _ = send("Runtime.callFunctionOn", Self.invocation("cancel", [.string(id)], document, byValue: true))
    }

    /// `group` names the handles that the answer may create, so that they can be released together.
    static func invocation(
        _ method: String, _ arguments: [JSONValue], _ document: PageDocument, byValue: Bool, group: String = ""
    ) -> JSONValue {
        [
            "objectId": .string(document.reader),
            "functionDeclaration": "function(name, args) { return this[name](...args); }",
            "arguments": [["value": .string(method)], ["value": .array(arguments)]],
            "returnByValue": .bool(byValue), "awaitPromise": true, "silent": true, "objectGroup": .string(group),
        ]
    }
}
