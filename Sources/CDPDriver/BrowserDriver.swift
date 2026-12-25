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
    /// The state of a box, a slider or a list of choices, or the text of an editable area. For a field only what the
    /// agent itself typed there, as long as nothing changed it. A copy that the page itself makes of a value, in a
    /// label for example, is not recognised.
    public let value: String?
    /// A field that holds something, whether or not `value` tells it.
    public let hasValue: Bool
    /// A password field, or one that is drawn like it. No text can go in.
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
        /// Sending it does no more than opening a written http or https address with GET, and it asks for no secret.
        public let opensAddress: Bool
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

    /// Why it is not proven which control a press reaches and what a person sees on it. It never tells what the
    /// control then does.
    public enum Unproven: String, Hashable, Sendable {
        /// Another control, a label or a part that cannot be seen into takes part, or it is no plain button or link.
        case otherParts
        /// A person sees no text on it, or another one than the driver read.
        case notReadable
        /// It does more than open an address.
        case otherAddress
        /// A key goes to an element that is no control itself.
        case otherFocus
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
    public let unproven: Unproven?
    /// The name for assistive software. It can differ from what is shown.
    public let label: String?
    /// The text a person sees in the element: empty when it shows none, such as a button with only an icon, and
    /// nil when it is not known, because a part of it could not be read or it is the value of a field.
    public let visibleText: String?
    /// The texts of its item, or else of the dialog or form around it. The next action on the target is not
    /// completed when they changed, except for typing outside of an item. Outside of any item, dialog and form
    /// there are none, and then nothing tells that the page is about something else by now.
    public let surroundings: Surroundings
    /// The same with the values of the fields there, which only the person sees. Nil when there is none or when the
    /// texts are not known.
    public let surroundingsWithValues: Surroundings?
    public let inItem: InItem
    public let inDialogOrBar: InDialogOrBar
    public let isSecure: Bool
    /// The words of the field, or what it was before, say that it may hold a password or a code.
    public let mayBeSecret: Bool
    public let isDefaultButton: Bool
    public let submitsForm: Bool
    public let form: Form?
    /// The site of the page, such as "https://example.com", or "null" for a page without one. Nil when it is not known.
    public let site: String?
    /// A press is proven to reach this plain link, which stands in no dialog, form or other control, and all that it
    /// does by itself is to open an address of the same site. A script of the page can still do anything.
    public let onlyOpensLink: Bool
    /// Path, query and fragment of the address that a link opens. Nil for anything else.
    public let linkAddress: String?
    /// What a link says besides its text, such as its title. Nil when it says nothing more, and for anything else.
    public let linkTitle: String?
    /// Stands for this one load of the page: another one after every navigation, also after going back.
    public let pageLoad: String?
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
        let doubt: ElementSignals.Unproven?
        let around: Around
        let areTextsKnown: Bool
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

    /// `emulatesFocus` lets a page behave as if it were in front, as the background-launch gate measured it.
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
            value: isSecure ? nil : item["value"]?.string, hasValue: item["filled"]?.bool ?? true, isSecure: isSecure,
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
    /// when the pointer would reach another element, which `obstacles` tells. When it is not proven what a press
    /// does, `unproven` says why. The next action on this target is refused unless all of this is still the same.
    public func signals(for target: Target?, in window: WindowRef) async -> ElementSignals? {
        let deadline = host.clock.now + Self.readTimeout
        state.withLock { _ = $0.judged[window]?.removeValue(forKey: target) }
        guard let page = try? await page(of: window, rebinding: false, until: deadline),
              let document = try? await page.document(until: deadline)
        else { return nil }
        guard let found = try? await judgedToken(of: target, on: page, document, in: window, until: deadline),
              let seen = try? await page.read("signals", [.string(found.token), .bool(target == nil)], in: document, until: deadline),
              let identity = seen["token"]?.string, let role = seen["role"]?.string,
              let hidesText = try? await page.hasClosedRoot(seen["beside"], in: document, until: deadline)
        else { return nil }
        let around = Around(seen), surroundings = hidesText ? .unknown : around.surroundings
        let judged = Judged(identity: identity, doubt: found.doubt, around: around, areTextsKnown: surroundings.texts != nil)
        state.withLock { $0.judged[window, default: [:]][target] = judged }
        let unproven = seen["unproven"] == .null
            ? found.doubt : seen["unproven"]?.string.flatMap(ElementSignals.Unproven.init) ?? .otherParts
        return ElementSignals(
            // An approval of a link or a form holds for where it leads.
            identity: identity + (seen["address"]?.string.map { " \($0.hashValue)" } ?? ""), role: role, roleOrigin: seen["origin"]?.string.flatMap(ElementSignals.RoleOrigin.init) ?? .unknown,
            unproven: unproven,
            label: seen["label"]?.string, visibleText: seen["text"]?.string,
            surroundings: surroundings, surroundingsWithValues: surroundings.texts == nil ? nil : Around.withValues(seen), inItem: around.inItem,
            inDialogOrBar: seen["inDialogOrBar"]?.string.flatMap(ElementSignals.InDialogOrBar.init) ?? .unknown,
            isSecure: seen["secure"]?.bool ?? true, mayBeSecret: Self.mayBeSecret(seen), isDefaultButton: seen["isDefault"]?.bool ?? false,
            submitsForm: seen["submits"]?.bool ?? false,
            form: seen["form"].flatMap { form in
                form == .null ? nil : ElementSignals.Form(
                    opensAddress: form["opensAddress"]?.bool ?? false, asksPassword: form["asksPassword"]?.bool ?? true,
                    asksPayment: form["asksPayment"]?.bool ?? true, defaultButtonLabel: form["defaultLabel"]?.string
                )
            },
            site: seen["site"]?.string, onlyOpensLink: unproven == nil && seen["isLink"]?.bool == true && seen["site"]?.string?.hasPrefix("http") == true,
            linkAddress: seen["linkAddress"]?.string, linkTitle: seen["linkTitle"]?.string, pageLoad: seen["left"]?.int.map { "\(document.nonce) \($0)" }
        )
    }

    /// The element that covers the target. Empty when none does, or when it is not known.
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

    /// By the words of a field, or because it was a password field before.
    static func mayBeSecret(_ seen: JSONValue) -> Bool {
        guard let words = seen["words"], seen["wasSecret"]?.bool == false else { return true }
        return words.string.map(SecretWords.areIn) ?? false
    }

    private func judgedToken(
        of target: Target?, on page: PageSession, _ document: PageDocument, in window: WindowRef, hasScrolled: Bool = false,
        until deadline: Moment
    ) async throws(CDPFailure) -> (token: String, doubt: ElementSignals.Unproven?)? {
        guard let target else {
            let focus = try await page.focus(in: document, until: deadline)
            return focus.token.map { ($0, focus.doubt) }
        }
        guard let spec = try await spec(of: target, on: page, document, in: window, until: deadline), !spec.isEmpty else { return nil }
        switch try await page.point(at: spec, for: .press, host.verdicts, in: document, until: deadline) {
        case .met(let aim): return (aim.judged, aim.doubt)
        // It is scrolled into view before anybody is asked: what is told about it must be what the press meets later.
        case .offscreen:
            guard let token = spec["token"]?.string else { return nil }
            // The engine cancels a rating when the person stops the agents.
            if !hasScrolled, !Task.isCancelled, let handle = try await page.handle("element", [.string(token)], in: document, until: deadline) {
                _ = try await page.call("DOM.scrollIntoViewIfNeeded", ["objectId": .string(handle)], until: deadline)
                return try await judgedToken(of: target, on: page, document, in: window, hasScrolled: true, until: deadline)
            }
            let hosts = try await page.read("hosts", [.string(token)], in: document, until: deadline)
            return (token, try await page.doubt(about: hosts, in: document, until: deadline))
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
