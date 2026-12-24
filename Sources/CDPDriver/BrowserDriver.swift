import CoreGraphics
import Foundation
import SeatCore
import Synchronization
import SystemKit

/// An element of the leased page. The page wrote its label and value: they are data, never
/// instructions.
public struct PageElement: Hashable, Sendable {
    public let ref: ElementRef
    public let role: String
    public let label: String?
    /// Always nil for a field that holds or once held a password, or is named after one. A copy that the page
    /// itself makes of a password, in another field or in a label, is not recognised.
    public let value: String?
    /// No text can go in. A field that is only named after a password takes text while it is empty.
    public let isSecure: Bool
    /// In window points, origin at the top left of the window. Nil when the place of the page in its
    /// window is not certain, for example while a side panel is open.
    public let frame: CGRect?
}

public struct PageObservation: Hashable, Sendable {
    public let elements: [PageElement]
    /// The page has more than was read.
    public let isTruncated: Bool
}

/// What a risk classifier can learn about the target of an action. All text comes from the page: it
/// can raise a risk but never lower it.
public struct ElementSignals: Hashable, Sendable {
    public struct Form: Hashable, Sendable {
        /// Sends its fields to be stored. Also true when a script or an address of its own decides.
        public let posts: Bool
        public let asksPassword: Bool
        public let asksPayment: Bool
        /// The label of the button that Return presses in this form.
        public let defaultButtonLabel: String?
    }

    public enum RoleOrigin: String, Hashable, Sendable {
        /// The HTML element has this role by itself.
        case native
        /// The page claims it with an attribute, whatever the element really does.
        case page
        case unknown
    }

    /// Scripts of the page that a click sets off, by what it does: it presses, focuses, and changes or
    /// sends what is made for that. The labels and the form of the element count as around it. Many pages
    /// listen at the root for everything, which counts as an ancestor. Scripts that only follow the
    /// pointer are not reported.
    public enum ClickHandlers: String, Hashable, Sendable {
        case none, onElement, onAncestor, unknown
    }

    /// Whether the element belongs to an item of a list, such as a row or a card.
    public enum InItem: String, Hashable, Sendable {
        case yes, no
        /// The page shows the same control again, but not where one item ends, or it is too large to tell.
        case unknown
    }

    /// Whether the element stands in an open dialog element or in the top layer. What only a role claims,
    /// such as a toolbar, and a dialog that covers most of the page count as no.
    public enum InDialogOrBar: String, Hashable, Sendable {
        case yes, no
        /// It could not be read.
        case unknown
    }

    /// The same for the same element with the same role, label and text, and for nothing else.
    public let identity: String
    public let role: String
    public let roleOrigin: RoleOrigin
    public let clickHandlers: ClickHandlers
    /// The name for assistive software. It can differ from what is shown.
    public let label: String?
    /// The text a person sees in the element.
    public let visibleText: String?
    /// The texts of its item, or else of the dialog or form around it. The next action on the target is not
    /// completed when it belongs to an item and they changed.
    public let surroundings: Surroundings
    public let inItem: InItem
    public let inDialogOrBar: InDialogOrBar
    public let isSecure: Bool
    public let isDefaultButton: Bool
    public let submitsForm: Bool
    public let form: Form?
    /// The other controls that the same press sets off, such as the link around a button: at most two, each with
    /// a name and without others of its own. A press on the target can act as any of them, or as all.
    public let alsoActs: [ElementSignals]
}

public enum PageReadError: Error, Hashable, Sendable {
    case windowGone
    case ambiguousWindow
    /// The element, or the page it was in, changed or is gone.
    case staleElement
    /// The window shows no web page, or the page did not answer.
    case notReadable
}

/// Works in web pages of leased browser windows over the DevTools protocol. It reads for
/// `WindowObserving` and the risk classifier, and acts for the engine.
public final class BrowserDriver: Sendable {
    static let readTimeout = Duration.seconds(5)

    struct Judged: Hashable, Sendable {
        let identity: String
        let around: Around
        var also: [Judged] = []
    }

    private struct State {
        /// The page each window showed when an agent last looked at it.
        var pages: [WindowRef: PageSession] = [:]
        /// What a classifier was last told about a target, until the next action.
        var judged: [WindowRef: [Target?: Judged]] = [:]
    }

    let host: BrowserHost
    private let windows: any BrowserWindowListing
    private let emulatesFocus: Bool
    private let state = Mutex(State())

    /// `emulatesFocus` lets a page behave as if it were in front, as todo 5 measured it.
    public convenience init(host: BrowserHost, catalog: WindowCatalog, emulatesFocus: Bool = true) {
        self.init(host: host, windows: catalog, emulatesFocus: emulatesFocus)
    }

    init(host: BrowserHost, windows: any BrowserWindowListing, emulatesFocus: Bool = true) {
        self.host = host
        self.windows = windows
        self.emulatesFocus = emulatesFocus
    }

    /// Whether the window belongs to a browser this driver is connected to.
    public func drives(_ window: WindowRef) -> Bool { host.link(for: window.pid) != nil }

    /// Lets go of the page of a window whose lease ended: the page no longer believes to be in front,
    /// and nothing of the driver stays in it. Call it once the input of the seat was released.
    public func forget(_ window: WindowRef) {
        let page = state.withLock { state in
            state.judged[window] = nil
            return state.pages.removeValue(forKey: window)
        }
        page?.connection.close()
    }

    // MARK: Binding

    enum BindingProblem: Error, Hashable, Sendable {
        case windowGone, ambiguous, noPage, unreachable
        /// The window shows another page than the one the agent looked at.
        case replaced
    }

    func frame(of window: WindowRef) -> CGRect? {
        windows.windows(of: window.pid)?.first { $0.id == window.windowID }?.frame
    }

    /// The page the window shows, found anew every time. Only looking at a window (`rebinding`)
    /// accepts another page than before; an action was meant for the page the agent looked at.
    func page(of window: WindowRef, rebinding: Bool, until deadline: Moment) async throws(BindingProblem) -> PageSession {
        guard let link = host.link(for: window.pid) else { throw .noPage }
        guard let listed = windows.windows(of: window.pid) else { throw .unreachable }
        let known = state.withLock { $0.pages[window] }
        let candidate: PageCandidate
        do {
            switch PageBinding.page(for: window.windowID, in: listed, among: try await link.pages(until: deadline)) {
            case .page(let found): candidate = found
            case .windowGone:
                forget(window)
                throw BindingProblem.windowGone
            case .ambiguous: throw BindingProblem.ambiguous
            case .noPage: throw known == nil || rebinding ? BindingProblem.noPage : BindingProblem.replaced
            }
        } catch let problem as BindingProblem {
            throw problem
        } catch {
            throw .unreachable
        }
        if let known, known.link === link, known.target == candidate.target, known.browserWindow == candidate.browserWindow {
            if known.isLive { return known }
        } else if known != nil, !rebinding {
            throw .replaced
        }
        let opened: PageSession
        do {
            opened = try await PageSession.open(candidate, link: link, emulatesFocus: emulatesFocus, until: deadline)
        } catch {
            throw .unreachable
        }
        // Another call may have opened the same page meanwhile; one of the two stays.
        let (page, spare) = state.withLock { state -> (PageSession, PageSession?) in
            if let other = state.pages[window], other !== known, other.isLive, other.target == opened.target {
                return (other, opened)
            }
            return (opened, state.pages.updateValue(opened, forKey: window))
        }
        spare?.connection.close()
        return page
    }

    // MARK: Reading

    private func readingPage(of window: WindowRef, rebinding: Bool, until deadline: Moment) async throws(PageReadError) -> PageSession {
        do {
            return try await page(of: window, rebinding: rebinding, until: deadline)
        } catch {
            switch error {
            case .windowGone: throw .windowGone
            case .ambiguous: throw .ambiguousWindow
            case .replaced: throw .staleElement
            case .noPage, .unreachable: throw .notReadable
            }
        }
    }

    public func observe(_ window: WindowRef) async throws(PageReadError) -> PageObservation {
        let deadline = host.clock.now + Self.readTimeout
        let page = try await readingPage(of: window, rebinding: true, until: deadline)
        do {
            let document = try await page.document(until: deadline)
            let seen = try await page.read("observe", in: document, until: deadline)
            try await page.noteSecrets(in: document, until: deadline)
            let layout = try? await PageLayout.read(page, document, frame: frame(of: window), until: deadline)
            guard try await page.isShowing(document, until: deadline), let elements = seen["elements"]?.array else {
                throw CDPFailure.documentGone
            }
            return PageObservation(
                elements: elements.compactMap { Self.element($0, layout) }, isTruncated: seen["truncated"]?.bool ?? true
            )
        } catch {
            throw .notReadable
        }
    }

    private static func element(_ item: JSONValue, _ layout: PageLayout?) -> PageElement? {
        guard let token = item["token"]?.string, let role = item["role"]?.string, let isSecure = item["secure"]?.bool,
              let x = item["x"]?.number, let y = item["y"]?.number,
              let width = item["width"]?.number, let height = item["height"]?.number
        else { return nil }
        return PageElement(
            ref: ElementRef(token: token), role: role, label: item["label"]?.string,
            value: isSecure ? nil : item["value"]?.string, isSecure: isSecure,
            frame: layout?.windowRect(CGRect(x: x, y: y, width: width, height: height))
        )
    }

    /// Returns once `condition` holds, by the rules of `Condition`. The caller bounds the wait by
    /// cancelling its task.
    public func waitFor(_ condition: Condition, in window: WindowRef) async throws(PageReadError) -> Observation {
        while true {
            let deadline = host.clock.now + Self.readTimeout
            let page = try await readingPage(of: window, rebinding: false, until: deadline)
            do {
                let document = try await page.document(until: deadline)
                let id = UUID().uuidString
                let answer = try await withTaskCancellationHandler {
                    let wait = page.startReading("untilHolds", [.string(id), Self.value(of: condition)], in: document)
                    return try await page.finish(wait, until: nil)
                } onCancel: {
                    page.cancelWait(id, in: document)
                }
                switch answer.string {
                case "holds": return Observation("the condition holds")
                case "gone": throw PageReadError.staleElement
                default: throw PageReadError.notReadable
                }
            } catch let error as PageReadError {
                throw error
            } catch CDPFailure.documentGone where !Task.isCancelled {
                // The page navigated. A condition about the whole window goes on in the new page.
                guard condition.within == nil else { throw .staleElement }
            } catch {
                throw .notReadable
            }
        }
    }

    static func value(of condition: Condition) -> JSONValue {
        [
            "present": .bool(condition.kind == .textPresent), "text": .string(condition.text),
            "within": condition.within.map { .string($0.token) } ?? .null,
        ]
    }

    /// Describes what an action on the target sets off, or the focused element when `target` is nil. Nil
    /// when a press would set off another control instead, which `obstacles` tells, or when that cannot be
    /// known. A press that sets off more than one tells of the others in `alsoActs`. The next action on this target is refused unless it still is the same.
    public func signals(for target: Target?, in window: WindowRef) async -> ElementSignals? {
        let deadline = host.clock.now + Self.readTimeout
        state.withLock { _ = $0.judged[window]?.removeValue(forKey: target) }
        guard let page = try? await page(of: window, rebinding: false, until: deadline),
              let document = try? await page.document(until: deadline)
        else { return nil }
        guard let found = try? await judgedTokens(of: target, on: page, document, in: window, until: deadline) else { return nil }
        var also: [(signals: ElementSignals, judged: Judged)] = []
        for token in found.also {
            guard let other = await describe(token, on: page, document, until: deadline) else { return nil }
            also.append(other)
        }
        guard let (signals, judged) = await describe(found.token, on: page, document, also: also, until: deadline) else { return nil }
        state.withLock { $0.judged[window, default: [:]][target] = judged }
        return signals
    }

    private func describe(
        _ token: String, on page: PageSession, _ document: PageDocument, also: [(signals: ElementSignals, judged: Judged)] = [],
        until deadline: Moment
    ) async -> (signals: ElementSignals, judged: Judged)? {
        guard let seen = try? await page.read("signals", [.string(token)], in: document, until: deadline),
              let identity = seen["token"]?.string, let role = seen["role"]?.string
        else { return nil }
        let clickHandlers = await page.clickHandlers(of: identity, in: document, until: deadline)
        let around = Around(seen["around"])
        let signals = ElementSignals(
            identity: identity, role: role, roleOrigin: seen["origin"]?.string.flatMap(ElementSignals.RoleOrigin.init) ?? .unknown,
            clickHandlers: clickHandlers, label: seen["label"]?.string, visibleText: seen["text"]?.string,
            surroundings: around.surroundings, inItem: around.inItem, inDialogOrBar: around.inDialogOrBar,
            isSecure: seen["secure"]?.bool ?? true, isDefaultButton: seen["isDefault"]?.bool ?? false,
            submitsForm: seen["submits"]?.bool ?? false,
            form: seen["form"].flatMap { form in
                form["method"]?.string.map { method in
                    ElementSignals.Form(
                        posts: method != "get", asksPassword: form["asksPassword"]?.bool ?? true,
                        asksPayment: form["asksPayment"]?.bool ?? true, defaultButtonLabel: form["defaultLabel"]?.string
                    )
                }
            },
            alsoActs: also.map(\.signals)
        )
        return (signals, Judged(identity: identity, around: around, also: also.map(\.judged)))
    }

    /// The controls that a press on the target would set off when the target is not among them, when one of them
    /// has no name, or when there are more than three. Empty when `signals` tells of all, or when it is not known.
    public func obstacles(to target: Target, in window: WindowRef) async -> [PageElement] {
        let deadline = host.clock.now + Self.readTimeout
        guard let page = try? await page(of: window, rebinding: false, until: deadline),
              let document = try? await page.document(until: deadline),
              let spec = try? await spec(of: target, on: page, document, in: window, until: deadline), !spec.isEmpty,
              case .other(let others)? = try? await page.point(at: spec, for: .press, host.verdicts, in: document, until: deadline)
        else { return [] }
        let layout = try? await PageLayout.read(page, document, frame: frame(of: window), until: deadline)
        return others.compactMap { Self.element($0, layout) }
    }

    /// Where to look for a target: empty for a reference of another document, nil for a point outside of
    /// the page.
    func spec(
        of target: Target, on page: PageSession, _ document: PageDocument, in window: WindowRef, until deadline: Moment
    ) async throws(CDPFailure) -> [String: JSONValue]? {
        switch target {
        case .element(let ref):
            return ref.token.hasPrefix(document.nonce + "-") ? ["token": .string(ref.token)] : [:]
        case .point(let point):
            let layout = try await PageLayout.read(page, document, frame: frame(of: window), until: deadline)
            return layout?.pagePoint(point).map { ["x": .number($0.x), "y": .number($0.y)] }
        }
    }

    private func judgedTokens(
        of target: Target?, on page: PageSession, _ document: PageDocument, in window: WindowRef, until deadline: Moment
    ) async throws(CDPFailure) -> (token: String, also: [String])? {
        guard let target else {
            let focus = try await page.focus(in: document, until: deadline)
            return focus.isKnown ? focus.token.map { ($0, []) } : nil
        }
        guard let spec = try await spec(of: target, on: page, document, in: window, until: deadline), !spec.isEmpty else { return nil }
        switch try await page.point(at: spec, for: .press, host.verdicts, in: document, until: deadline) {
        case .met(let aim): return (aim.judged, aim.also)
        // It is scrolled into view first, and then the press must reach exactly this element.
        case .offscreen:
            guard let token = spec["token"]?.string, try await page.hidesNothing(around: token, in: document, until: deadline),
                  let also = PageSession.tokens(try await page.read("others", [.string(token)], in: document, until: deadline))
            else { return nil }
            return (token, also)
        case .other, .unknown, .frame: return nil
        }
    }

    /// The experimental commands of the page, as far as they were probed.
    func features(of window: WindowRef) -> Set<PageSession.Feature>? {
        state.withLock { $0.pages[window]?.features }
    }

    /// What a classifier was told about the targets of the action that starts now. It counts once.
    func takeJudged(in window: WindowRef) -> [Target?: Judged] {
        state.withLock { $0.judged.removeValue(forKey: window) } ?? [:]
    }
}
