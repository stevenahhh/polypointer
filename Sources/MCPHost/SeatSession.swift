import Foundation
import MCP
import SeatCore
import SeatEngine

/// One connection's seat: runs its tool calls against the engine and keeps every receipt until the
/// bytes that carry it were written to the client. A result that a tool returned proves nothing:
/// the SDK sends no response when the request was cancelled, the input ended or the server stops.
///
/// Until then a receipt also goes into every later result, so the client may see one twice; its
/// number tells. Written means handed to the socket: a client that is gone, or that never reads what
/// it was sent, is not told, and nobody can tell it.
actor SeatSession {
    private struct Outcome {
        var fields: [String: Value]
        var image: ObservedImage?
        var receipt: Int?
        var isError = false
    }

    /// With this many receipts waiting, new actions are refused instead of dropping one.
    static let keptReceipts = 64

    private let seat: SeatID
    private let engine: SeatEngine
    private let denyList: LeaseDenyList
    private let windows: any WindowListing
    private let observer: any WindowObserving
    private let clock: any EngineClock
    private let limits: SeatServerLimits

    private var running = 0
    private var acting = 0
    private var closed = false
    private var actionsEnded: CheckedContinuation<Void, Never>?
    private var lastReceipt = 0
    private var undelivered: [Int: [String: Value]] = [:]

    init(
        seat: SeatID, engine: SeatEngine, denyList: LeaseDenyList, windows: any WindowListing, observer: any WindowObserving,
        clock: any EngineClock, limits: SeatServerLimits
    ) {
        self.seat = seat
        self.engine = engine
        self.denyList = denyList
        self.windows = windows
        self.observer = observer
        self.clock = clock
        self.limits = limits
    }

    /// Refuses new calls and waits until every action has its receipt. Call it after the seat
    /// closed, which ends every action.
    func finish() async {
        closed = true
        if acting > 0 { await withCheckedContinuation { actionsEnded = $0 } }
    }

    /// The receipts the client was not told of yet.
    var undeliveredFields: [String: Value] { undeliveredFields(except: nil) }

    /// Forgets the receipts in a message that was written to the client.
    func delivered(_ message: Data) {
        guard !undelivered.isEmpty, let message = try? JSONDecoder().decode(Value.self, from: message) else { return }
        for part in message.arrayValue ?? [message] {
            let part = part.objectValue
            let body = part?["result"]?.objectValue?["structuredContent"] ?? part?["params"]?.objectValue?["data"]
            guard let body = body?.objectValue else { continue }
            for receipt in [body] + (body["earlier_receipts"]?.arrayValue?.compactMap(\.objectValue) ?? []) {
                if let number = receipt["receipt"]?.intValue { undelivered[number] = nil }
            }
        }
    }

    /// `window` is the one the request is for. If the seat holds another by now, nothing is done.
    func call(_ tool: SeatTool, _ values: [String: Value], in window: WindowRef? = nil) async throws -> CallTool.Result {
        var outcome: Outcome
        do throws(ToolProblem) {
            guard !closed else { throw ToolProblem(.unknownSeat) }
            guard running < limits.concurrentCalls else {
                throw ToolProblem(code: "too_many_calls", message: "Too many calls are running. Wait for one to finish.")
            }
            running += 1
            defer { running -= 1 }
            outcome = try await run(tool, ToolArguments(values, allowed: tool.allowedArguments), in: window)
        } catch {
            guard error.code != ToolProblem.invalidArguments else { throw MCPError.invalidParams(error.message) }
            outcome = Outcome(fields: ["error": .string(error.code), "message": .string(error.message)], isError: true)
            if let reason = error.reason { outcome.fields["reason"] = .string(reason) }
        }
        outcome.fields.merge(undeliveredFields(except: outcome.receipt)) { own, _ in own }
        return try .json(outcome.fields, image: outcome.image, isError: outcome.isError)
    }

    private func undeliveredFields(except own: Int?) -> [String: Value] {
        let others = undelivered.filter { $0.key != own }.sorted { $0.key < $1.key }
        guard !others.isEmpty else { return [:] }
        return ["earlier_receipts": .array(others.map { .object($0.value) })]
    }

    private static func fields(_ receipt: ActionReceipt, of intent: Intent, number: Int) -> [String: Value] {
        var fields = receipt.fields
        fields["receipt"] = .int(number)
        // Observing again helps only an agent that named an element.
        if case .refused(.staleElement) = receipt.outcome, !intent.namesElements { fields["reason"] = "target_unknown" }
        if case .refused(.tabNotSelected) = receipt.outcome { fields["advice"] = .string(ToolProblem.tabNotSelected.message) }
        if case .uncertain = receipt.outcome, intent.lacksExpectation {
            fields["advice"] = "Look at the window before anything else. Next time name in 'expect' what should change, so the receipt can say done."
        }
        return fields
    }

    /// A tool that reads the Mac gives nothing while agents are stopped. The engine says whether they are, and it
    /// is asked again directly before the answer goes out, also before one that says why the read failed. So nothing read
    /// before a stop outlives it, not even when the person has let agents go on by then.
    private func run(_ tool: SeatTool, _ arguments: ToolArguments, in window: WindowRef?) async throws(ToolProblem) -> Outcome {
        let stops = engine.stopCount
        guard tool.readsTheMac else { return try await dispatch(tool, arguments, in: window, stops) }
        try await requireRunning(since: stops)
        let outcome: Outcome
        do throws(ToolProblem) { outcome = try await dispatch(tool, arguments, in: window, stops) } catch {
            try await requireRunning(since: stops)
            throw error
        }
        try await requireRunning(since: stops)
        return outcome
    }

    private func requireRunning(since stops: UInt64) async throws(ToolProblem) {
        if let cause = await engine.currentStop() { throw .stopped(cause) }
        guard engine.stopCount == stops else { throw .stoppedMeanwhile }
    }

    private func dispatch(
        _ tool: SeatTool, _ arguments: ToolArguments, in window: WindowRef?, _ stops: UInt64
    ) async throws(ToolProblem) -> Outcome {
        switch tool {
        case .windowsList:
            return try await listWindows()
        case .windowLease:
            return try await lease(arguments.windowID(), stops)
        case .observe:
            return try await observe(window, includeImage: arguments.bool("include_image"), stops)
        case .waitFor:
            return try await waitFor(arguments, in: window, stops)
        case .click:
            return try await perform(
                .click(arguments.requiredTarget("target"), expect: arguments.condition("expect")), arguments, in: window)
        case .typeText:
            return try await perform(
                .typeText(arguments.requiredString("text"), into: arguments.target("target")), arguments, in: window)
        case .pressKey:
            return try await perform(.pressKey(arguments.keyPress(), expect: arguments.condition("expect")), arguments, in: window)
        case .scroll:
            return try await perform(
                .scroll(
                    arguments.requiredTarget("target"), dx: arguments.number("dx") ?? 0, dy: arguments.number("dy") ?? 0
                ), arguments, in: window)
        case .drag:
            return try await perform(
                .drag(
                    from: arguments.requiredTarget("from"), to: arguments.requiredTarget("to"),
                    kind: arguments.dragKind(), expect: arguments.condition("expect")
                ), arguments, in: window)
        }
    }

    private func perform(_ intent: Intent, _ arguments: ToolArguments, in window: WindowRef?) async throws(ToolProblem) -> Outcome {
        let risk = try arguments.declaredRisk()
        // The lease can move at any time until the engine compares it with `window`, in the same step
        // that starts the action.
        // While agents are stopped nobody looks at the windows, and the engine answers with the receipt.
        if let window, await engine.currentStop() == nil, await engine.leasedWindow(for: seat) == window {
            do throws(ToolProblem) { try await requireKnown(window) } catch {
                if let cause = await engine.currentStop() { throw .stopped(cause) }
                throw error
            }
        }
        // From here to the engine nothing else runs in this session. An action that got there after
        // `finish` would have a receipt that nobody is told of.
        guard !closed else { throw ToolProblem(.unknownSeat) }
        guard undelivered.count < Self.keptReceipts else {
            throw ToolProblem(
                code: "receipts_pending", message: "Read the earlier receipts in this result first. Nothing was done."
            )
        }
        acting += 1
        let receipt = await engine.perform(intent, seat: seat, in: window, declaredRisk: risk)
        acting -= 1
        lastReceipt += 1
        let number = lastReceipt
        let fields = Self.fields(receipt, of: intent, number: number)
        undelivered[number] = fields
        if acting == 0 {
            actionsEnded?.resume()
            actionsEnded = nil
        }
        return Outcome(fields: fields, receipt: number, isError: !receipt.succeeded)
    }

    /// The windows an agent may know of. The others are left out here, before anything else looks at
    /// them, so a hidden window cannot be told from one that does not exist.
    private func catalog() async throws(ToolProblem) -> [WindowDescription] {
        let raced = await race(until: clock.now + limits.readTimeout, on: clock, { [windows] in
            await Result { () async throws(PerceptionError) in try await windows.windows() }
        })
        return try Self.value(raced).filter { !denyList.denies($0.bundleIdentifier) }
    }

    /// The engine checks the app of a window only when it is leased. If it counts as denied or
    /// unidentified later, or the window is gone, the lease is worth nothing here, and the answer is
    /// the one for a window that does not exist. The lease itself ends only when the engine is told
    /// that the window closed or the seat takes another one.
    private func requireKnown(_ window: WindowRef) async throws(ToolProblem) {
        guard try await catalog().contains(where: { $0.window == window }) else { throw .windowGone }
    }

    private func listWindows() async throws(ToolProblem) -> Outcome {
        let listed = try await catalog()
        windows.learn()
        let leased = await engine.leasedWindow(for: seat)
        return Outcome(fields: ["windows": .array(listed.map { entry in
            var fields: [String: Value] = [
                "window_id": .int(Int(entry.window.windowID)), "pid": .int(Int(entry.window.pid)),
                "leased_by_you": .bool(entry.window == leased),
            ]
            if let app = entry.appName { fields["app"] = .string(app) }
            if let bundle = entry.bundleIdentifier { fields["bundle_id"] = .string(bundle) }
            if let title = entry.title { fields["title"] = .string(title) }
            return .object(fields)
        })])
    }

    /// The agent names only a window identifier; the process and the app come from the catalog.
    private func lease(_ id: UInt32, _ stops: UInt64) async throws(ToolProblem) -> Outcome {
        guard let entry = try await catalog().first(where: { $0.window.windowID == id }) else { throw .windowGone }
        windows.learn()
        let candidate = LeaseCandidate(
            window: entry.window, bundleIdentifier: entry.bundleIdentifier,
            otherTabs: await engine.tabs?.otherTabs(of: entry.window) ?? [], identity: entry.identity
        )
        do throws(LeaseError) {
            try await engine.lease(candidate, for: seat, unlessStoppedSince: stops)
        } catch {
            throw ToolProblem(error)
        }
        var fields: [String: Value] = ["leased_window_id": .int(Int(id))]
        if entry.isOnOtherSpace, await !isUnselectedTab(entry.window) { fields["advice"] = .string(ToolProblem.windowOnOtherSpace.message) }
        return Outcome(fields: fields)
    }

    private func observe(_ window: WindowRef?, includeImage: Bool, _ stops: UInt64) async throws(ToolProblem) -> Outcome {
        let raced = try await whileLeased(window, for: limits.readTimeout, stops) { [observer] window in
            await Result { () async throws(PerceptionError) in
                try await observer.observe(window, includeImage: includeImage)
            }
        }
        let seen = try Self.value(raced)
        var fields: [String: Value] = [:]
        if let elements = seen.elements {
            fields["elements"] = .array(elements.map(\.fields))
        } else {
            fields["elements_missing"] = .string(ToolProblem.noElements.code)
        }
        if let blocker = seen.blockedBy { fields["blocked_by"] = .string(blocker.rawValue) }
        if let image = seen.image { fields["image_pixels_per_point"] = .double(image.scale) }
        return Outcome(fields: fields, image: seen.image)
    }

    private func waitFor(_ arguments: ToolArguments, in window: WindowRef?, _ stops: UInt64) async throws(ToolProblem) -> Outcome {
        guard let condition = try arguments.condition("condition") else { throw .invalid("'condition' is required.") }
        let seconds = try arguments.number("timeout_seconds") ?? 10
        guard seconds > 0, seconds <= 60 else { throw .invalid("'timeout_seconds' must be above 0 and at most 60.") }
        let raced = try await whileLeased(window, for: .seconds(seconds), stops) { [observer] window in
            await Result { () async throws(PerceptionError) in try await observer.waitFor(condition, in: window) }
        }
        if case .timedOut = raced { return Outcome(fields: ["met": false, "reason": "timed_out"]) }
        return Outcome(fields: ["met": true, "observed": .string(try Self.value(raced).summary)])
    }

    /// Reads `window` for at most `duration`, and only while the seat holds it and agents are not stopped: a lease
    /// that ends or moves, or a stop, ends the read, and nothing read from the window is returned. The same
    /// holds when the agent may no longer know of the window after the read.
    private func whileLeased<T: Sendable>(
        _ window: WindowRef?, for duration: Duration, _ stops: UInt64, _ read: @escaping @Sendable (WindowRef) async -> Result<T, PerceptionError>
    ) async throws(ToolProblem) -> Raced<Result<T, PerceptionError>> {
        let events = engine.cursorEvents()
        guard let window, await engine.leasedWindow(for: seat) == window else { throw .noLease }
        try await requireKnown(window)
        guard await !isUnselectedTab(window) else { throw .tabNotSelected }
        let raced = await race(
            until: clock.now + duration, on: clock,
            { [seat] () -> Result<T, PerceptionError>? in
                for await update in events {
                    switch update.event {
                    case .leased(seat, let now) where now != window: return nil
                    case .closed(seat), .stopped: return nil
                    default: continue
                    }
                }
                return nil
            },
            { await read(window) }
        )
        // A stop ends the read, and what it read is dropped.
        try await requireRunning(since: stops)
        // Asked first, so that nothing slow comes after the last look at the lease and the app.
        let isTabLeft = await isUnselectedTab(window)
        guard await engine.leasedWindow(for: seat) == window else { throw .noLease }
        if case .cancelled = raced { return .cancelled }
        try await requireKnown(window)
        switch raced {
        // The read may have seen the other tab, or took the leased one for a window that is gone.
        case .value(_?) where isTabLeft: throw .tabNotSelected
        case .value(let result?): return .value(result)
        case .value(nil): throw .noLease
        case .timedOut: return .timedOut
        case .cancelled: return .cancelled
        }
    }

    private func isUnselectedTab(_ window: WindowRef) async -> Bool { await engine.tabs?.isUnselectedTab(window) == true }

    private static func value<T>(_ raced: Raced<Result<T, PerceptionError>>) throws(ToolProblem) -> T {
        switch raced {
        case .value(.success(let value)): return value
        case .value(.failure(let error)): throw ToolProblem(error)
        case .timedOut: throw .timedOut
        case .cancelled: throw .cancelled
        }
    }
}

private extension Intent {
    var lacksExpectation: Bool {
        switch self {
        case .click(_, let expect), .pressKey(_, let expect), .drag(_, _, _, let expect): expect == nil
        case .hover, .typeText, .scroll: false
        }
    }

    var namesElements: Bool {
        allTargets.allSatisfy { if case .element? = $0 { true } else { false } }
    }
}

private extension Result {
    init(_ body: () async throws(Failure) -> Success) async {
        do throws(Failure) { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
