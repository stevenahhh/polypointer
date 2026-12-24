import MCP
import SeatCore
import SeatEngine

/// One connection's seat: runs its tool calls against the engine and keeps receipts that could
/// not be delivered, because MCP sends no response to a cancelled request.
actor SeatSession {
    private struct Outcome {
        var fields: [String: Value]
        var image: ObservedImage?
        var receipt: ActionReceipt?
    }

    private static let keptReceipts = 64

    private let seat: SeatID
    private let engine: SeatEngine
    private let windows: any WindowListing
    private let observer: any WindowObserving
    private let clock: any EngineClock
    private let limits: SeatServerLimits

    private var running = 0
    private var closed = false
    private var idle: CheckedContinuation<Void, Never>?
    private var undelivered: [ActionReceipt] = []
    private var forgotten = 0

    init(
        seat: SeatID, engine: SeatEngine, windows: any WindowListing, observer: any WindowObserving,
        clock: any EngineClock, limits: SeatServerLimits
    ) {
        self.seat = seat
        self.engine = engine
        self.windows = windows
        self.observer = observer
        self.clock = clock
        self.limits = limits
    }

    /// Refuses new calls, waits for the running ones and returns what the agent was never told.
    /// Call it after the seat closed: that ends every action and every wait for the window.
    func finish() async -> [String: Value] {
        closed = true
        if running > 0 { await withCheckedContinuation { idle = $0 } }
        return takeUndelivered()
    }

    func call(_ tool: SeatTool, _ values: [String: Value]) async throws -> CallTool.Result {
        do throws(ToolProblem) {
            guard !closed else { throw ToolProblem(.unknownSeat) }
            guard running < limits.concurrentCalls else {
                throw ToolProblem(code: "too_many_calls", message: "Too many calls are running. Wait for one to finish.")
            }
            running += 1
            defer { callEnded() }
            var outcome = try await run(tool, ToolArguments(values, allowed: tool.allowedArguments))
            if closed || Task.isCancelled {
                if let receipt = outcome.receipt { keep(receipt) }
            } else {
                outcome.fields.merge(takeUndelivered()) { own, _ in own }
            }
            return try Self.result(outcome)
        } catch {
            return try .json(["error": .string(error.code), "message": .string(error.message)], isError: true)
        }
    }

    private static func result(_ outcome: Outcome) throws(ToolProblem) -> CallTool.Result {
        do {
            return try .json(outcome.fields, image: outcome.image, isError: outcome.receipt.map { !$0.succeeded } ?? false)
        } catch {
            throw ToolProblem(code: "internal_error", message: "The result could not be encoded.")
        }
    }

    private func callEnded() {
        running -= 1
        guard running == 0 else { return }
        idle?.resume()
        idle = nil
    }

    private func keep(_ receipt: ActionReceipt) {
        undelivered.append(receipt)
        if undelivered.count > Self.keptReceipts {
            undelivered.removeFirst()
            forgotten += 1
        }
    }

    private func takeUndelivered() -> [String: Value] {
        guard !undelivered.isEmpty else { return [:] }
        defer {
            undelivered = []
            forgotten = 0
        }
        var fields: [String: Value] = ["earlier_receipts": .array(undelivered.map { .object($0.fields) })]
        if forgotten > 0 { fields["earlier_receipts_dropped"] = .int(forgotten) }
        return fields
    }

    private func run(_ tool: SeatTool, _ arguments: ToolArguments) async throws(ToolProblem) -> Outcome {
        switch tool {
        case .windowsList:
            return try await listWindows()
        case .windowLease:
            return try await lease(arguments.windowID())
        case .observe:
            return try await observe(includeImage: arguments.bool("include_image"))
        case .waitFor:
            return try await waitFor(arguments)
        case .click:
            return try await perform(
                .click(arguments.requiredTarget("target"), expect: arguments.expectation()), arguments)
        case .typeText:
            return try await perform(
                .typeText(arguments.requiredString("text"), into: arguments.target("target")), arguments)
        case .pressKey:
            let key = KeyPress(key: try arguments.requiredString("key"), modifiers: try arguments.modifiers())
            return try await perform(.pressKey(key, expect: arguments.expectation()), arguments)
        case .scroll:
            return try await perform(
                .scroll(
                    arguments.requiredTarget("target"), dx: arguments.number("dx") ?? 0, dy: arguments.number("dy") ?? 0
                ), arguments)
        case .drag:
            return try await perform(
                .drag(
                    from: arguments.requiredTarget("from"), to: arguments.requiredTarget("to"),
                    kind: arguments.dragKind(), expect: arguments.expectation()
                ), arguments)
        }
    }

    private func perform(_ intent: Intent, _ arguments: ToolArguments) async throws(ToolProblem) -> Outcome {
        let receipt = await engine.perform(intent, seat: seat, declaredRisk: try arguments.declaredRisk())
        return Outcome(fields: receipt.fields, receipt: receipt)
    }

    private func catalog() async throws(ToolProblem) -> [WindowDescription] {
        let raced = await race(until: clock.now + limits.readTimeout, on: clock, { [windows] in
            await Result { () async throws(PerceptionError) in try await windows.windows() }
        })
        return try Self.value(raced)
    }

    private func listWindows() async throws(ToolProblem) -> Outcome {
        let listed = try await catalog()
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
    private func lease(_ id: UInt32) async throws(ToolProblem) -> Outcome {
        guard let entry = try await catalog().first(where: { $0.window.windowID == id }) else { throw .windowGone }
        let candidate = LeaseCandidate(window: entry.window, bundleIdentifier: entry.bundleIdentifier)
        do throws(LeaseError) {
            try await engine.lease(candidate, for: seat)
        } catch {
            throw ToolProblem(error)
        }
        return Outcome(fields: ["leased_window_id": .int(Int(id))])
    }

    private func observe(includeImage: Bool) async throws(ToolProblem) -> Outcome {
        let raced = try await whileLeased(for: limits.readTimeout) { [observer] window in
            await Result { () async throws(PerceptionError) in
                try await observer.observe(window, includeImage: includeImage)
            }
        }
        let seen = try Self.value(raced)
        var fields: [String: Value] = ["elements": .array(seen.elements.map(\.fields))]
        if let image = seen.image { fields["image_pixels_per_point"] = .double(image.scale) }
        return Outcome(fields: fields, image: seen.image)
    }

    private func waitFor(_ arguments: ToolArguments) async throws(ToolProblem) -> Outcome {
        let condition = Expectation(condition: try arguments.requiredString("condition"))
        let seconds = try arguments.number("timeout_seconds") ?? 10
        guard seconds > 0, seconds <= 60 else { throw .invalid("'timeout_seconds' must be above 0 and at most 60.") }
        let raced = try await whileLeased(for: .seconds(seconds)) { [observer] window in
            await Result { () async throws(PerceptionError) in try await observer.waitFor(condition, in: window) }
        }
        if case .timedOut = raced { return Outcome(fields: ["met": false, "reason": "timed_out"]) }
        return Outcome(fields: ["met": true, "observed": .string(try Self.value(raced).summary)])
    }

    /// Reads the leased window for at most `duration`, and only while the seat keeps it: a lease
    /// that ends or moves ends the read, and nothing read from the window is returned.
    private func whileLeased<T: Sendable>(
        for duration: Duration, _ read: @escaping @Sendable (WindowRef) async -> Result<T, PerceptionError>
    ) async throws(ToolProblem) -> Raced<Result<T, PerceptionError>> {
        let events = engine.cursorEvents()
        guard let window = await engine.leasedWindow(for: seat) else { throw .noLease }
        let raced = await race(
            until: clock.now + duration, on: clock,
            { [seat] () -> Result<T, PerceptionError>? in
                for await event in events {
                    switch event {
                    case .leased(seat, let now) where now != window: return nil
                    case .closed(seat): return nil
                    default: continue
                    }
                }
                return nil
            },
            { await read(window) }
        )
        guard await engine.leasedWindow(for: seat) == window else { throw .noLease }
        switch raced {
        case .value(let result?): return .value(result)
        case .value(nil): throw .noLease
        case .timedOut: return .timedOut
        case .cancelled: return .cancelled
        }
    }

    private static func value<T>(_ raced: Raced<Result<T, PerceptionError>>) throws(ToolProblem) -> T {
        switch raced {
        case .value(.success(let value)): return value
        case .value(.failure(let error)): throw ToolProblem(error)
        case .timedOut: throw .timedOut
        case .cancelled: throw .cancelled
        }
    }
}

private extension Result {
    init(_ body: () async throws(Failure) -> Success) async {
        do throws(Failure) { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
