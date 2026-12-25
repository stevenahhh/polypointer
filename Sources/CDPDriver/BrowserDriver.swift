import CoreGraphics
import Foundation
import SeatCore
import Synchronization
import SystemKit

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
