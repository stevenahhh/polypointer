import AppKit
import HIDPointers
import MCPHost

/// Can one mouse be taken from the system, so that it no longer moves the system cursor?
///   seize-gate                 the gate; the mouse to seize is named in POLY_SEIZE_DEVICE=<vendor>:<product>
///                              and the one that stays in POLY_KEEP_DEVICE. The passive run must have seen
///                              both move. Otherwise nothing is opened and the result is untested
///     --unplug                 instead, whether unplugging the seized device releases it
///   seize-gate --listen [--seconds N]
///                              the passive run; needs gui-run --attended. It seizes nothing. The person
///                              moves the mouse to seize, then the one that stays, N seconds each
///   seize-gate --rest [--unplug]
///                              needs gui-run --attended. Tells the person what comes next, and ends when
///                              the Mac has been idle long enough for the gate to start
///   seize-gate --guide-images DIR
///                              writes what the person reads as images; shows no window
///   seize-gate --self-check    what another program could try; opens no device, shows no window
///   seize-gate --simulate-devices keyboard,only-mouse
///                              what the gate would do with invented devices; touches no real one
/// The gate seizes in a child process, `--hold`, which can be killed as a crashed app would be. The child
/// obeys only a parent that runs this build and made its socket (`OwnParent`), and takes its order from there
/// and not from arguments. It checks both mice again itself, and gives the seized one back when its parent or the other mouse is gone,
/// when the lid moves, or after `holdLimit`. An alarm ends it shortly after that even if it hangs, and macOS
/// then closes the device.
enum SeizeGate {
    private static let variable = "POLY_SEIZE_DEVICE", keepVariable = "POLY_KEEP_DEVICE"
    /// In the temporary directory of this user. It holds numbers of the I/O registry, which end with the boot.
    private static var proofPath: String { NSTemporaryDirectory() + "polypointer-moved-mice.json" }
    private static let proofLimit = 1800.0
    /// Less than this in the passive run may be a push against the desk.
    private static let clearMovement = 300
    fileprivate static let holdLimit = 200.0
    private static let answerTime = 5.0
    /// The system tears a killed process down on its own time.
    private static let releaseTime = 2.0
    private static let personTime = 60.0
    private static let quietTime = 2.0
    /// The person moves the mouse for at least this long and this far: two inches of a usual mouse.
    private static let leastTime = 3.0
    private static let enoughMovement = 2000
    /// One second more than gui-run asks for.
    private static let restTime = 61.0
    private static let restLimit = 600.0
    /// Time to read a page that waits for nothing.
    private static let readingTime = 10.0
    private static let introTime = 20.0
    /// The first seizure waits this long after the page has appeared.
    private static let noticeTime = 5.0
    @MainActor static let guide = SeizeGuide()

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        }
        if arguments.contains("--simulate-devices") { return simulate(value("--simulate-devices") ?? "") }
        if arguments.contains("--guide-images") {
            guard let directory = value("--guide-images") else { return ExitCode.usage }
            return SeizeGuide.draw(in: directory) ? ExitCode.ok : ExitCode.failure
        }
        if arguments.contains("--hold") {
            signal(SIGALRM, SIG_DFL)
            alarm(UInt32(holdLimit + 10))
            do throws(OwnParent.Refusal) {
                let (data, parent) = try OwnParent.order(over: STDIN_FILENO)
                guard let order = try? JSONDecoder().decode(HoldOrder.self, from: data) else { return ExitCode.usage }
                return await hold(order, for: parent)
            } catch {
                Run.write(["ev": "notOpened", "why": error.rawValue], to: STDOUT_FILENO)
                return ExitCode.failure
            }
        }
        if arguments.contains("--self-check") { return await SeizeCheck.run() }
        let seizes = !arguments.contains("--listen") && !arguments.contains("--rest")
        if seizes, let why = refusalToSeize(isRun: Run.runDirectory != nil, attended: Run.attended) {
            Run.say(why)
            return ExitCode.usage
        }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }
        if arguments.contains("--listen") {
            guard let seconds = Double(value("--seconds") ?? "8"), (3...30).contains(seconds) else {
                Run.say("--seconds takes a number from 3 to 30")
                return ExitCode.usage
            }
            return await listen(seconds)
        }
        let unplug = arguments.contains("--unplug")
        return arguments.contains("--rest") ? await rest(unplug: unplug) : await measure(unplug: unplug)
    }

    /// Input of the person does not end an attended run, but while a mouse is seized any key must.
    static func refusalToSeize(isRun: Bool, attended: Bool) -> String? {
        if !isRun { return "only scripts/gui-run starts the gate" }
        return attended ? "nothing is seized in an attended run, because no key would end it" : nil
    }

    // MARK: - Before the gate

    /// The mouse with the cable goes on by radio when its cable is pulled, if this receiver is attached.
    private static let radioReceiver = DeviceName(vendor: 0x046D, product: 0xC539)

    /// Tells the person as well, because step 3 cannot start then.
    @MainActor
    private static func isRadioAttached() async -> Bool {
        guard HIDInterface.attached().contains(where: { $0.name == radioReceiver }) else { return false }
        Run.say("the receiver \(radioReceiver) is attached, so the mouse would go on by radio; remove it before --unplug")
        guide.show(.receiverAttached)
        try? await Task.sleep(for: .seconds(readingTime))
        return true
    }

    @MainActor
    private static func rest(unplug: Bool) async -> Int32 {
        guard Run.attended else {
            Run.say("--rest needs the person: scripts/gui-run --attended ProbeDriver seize-gate --rest")
            return ExitCode.usage
        }
        guard await HumanSentinel.guardRun(tag: UInt64.random(in: 1...UInt64.max)) != nil else { return ExitCode.notRun }
        if unplug, await isRadioAttached() { return ExitCode.failure }
        guide.show(unplug ? .restBeforeUnplug : .restBeforeSeize)
        let limit = Deadline(restLimit)
        while limit.left > 0 {
            let now = IdleReading.now(), idle = min(now.hid, now.coreGraphics)
            if idle >= restTime { return ExitCode.ok }
            try? await Task.sleep(for: .seconds(restTime - idle + 0.1))
        }
        Run.say("the Mac was in use for ten minutes")
        return ExitCode.notRun
    }

    // MARK: - Passive

    @MainActor
    private static func listen(_ seconds: Double) async -> Int32 {
        guard Run.attended else {
            Run.say("--listen needs the person: scripts/gui-run --attended ProbeDriver seize-gate --listen")
            return ExitCode.usage
        }
        guard await HumanSentinel.guardRun(tag: UInt64.random(in: 1...UInt64.max)) != nil else { return ExitCode.notRun }
        unlink(proofPath)
        explainSounds(unplug: false)
        guide.show(.intro)
        try? await Task.sleep(for: .seconds(introTime))
        for (sound, page) in [(Sound.move, SeizePage.highSound), (.stop, .deepSound), (.done, .longSound)] {
            cue(sound, "sample: \(sound.rawValue)", page)
            try? await Task.sleep(for: .seconds(3))
        }
        func again() async -> Int32 {
            guide.show(.listenAgain)
            try? await Task.sleep(for: .seconds(readingTime))
            return ExitCode.failure
        }
        guard await guide.appears() else {
            Run.say("the page is not on the screen, so no mouse is read")
            return ExitCode.notRun
        }
        guard let first = await movingMouse("the SECOND mouse, the one to be seized", .moveCable, seconds),
              let second = await movingMouse("the mouse you KEEP using", .moveOther, seconds)
        else { return await again() }
        let seize = first.name, keep = second.name, moved = first.interfaces.union(second.interfaces)
        let all = HIDInterface.attached()
        do throws(SeizeRefusal) {
            _ = try SeizePolicy.interfaces(of: seize, staying: keep, moved: moved, among: all)
        } catch {
            Run.say("\(seize) must not be seized while \(keep) stays: \(error.rawValue)")
            return await again()
        }
        guard let proof = try? JSONEncoder().encode(MovementProof(interfaces: moved)),
              Run.create(proof, at: proofPath)
        else {
            Run.say("cannot store which mice moved")
            return ExitCode.failure
        }
        let hasRadio = all.contains { $0.name == radioReceiver }
        if hasRadio { Run.say("the receiver \(radioReceiver) is attached; remove it before --unplug") }
        Run.write(["type": "mice", "seize": "\(seize)", "keep": "\(keep)"], to: STDOUT_FILENO)
        cue(.done, "if both are right, confirm them within 30 minutes: \(variable)=\(seize) \(keepVariable)=\(keep)",
            hasRadio ? .listenedWithReceiver : .listened)
        try? await Task.sleep(for: .seconds(readingTime))
        return ExitCode.ok
    }

    /// The one mouse that moves in this time. It listens to movement only.
    @MainActor
    private static func movingMouse(
        _ which: String, _ page: SeizePage, _ seconds: Double
    ) async -> (name: DeviceName, interfaces: Set<UInt64>)? {
        var movement: [HIDInterface: Int] = [:]
        let reader: PointerReader
        do {
            reader = try PointerReader(
                HIDInterface.attached().filter(\.isMouse), seize: false, whileAllowed: { guide.isOnScreen }
            ) { event in
                if case .moved(let interface, let distance) = event { movement[interface, default: 0] += distance }
            }
        } catch {
            Run.say("cannot listen: \(error)")
            return nil
        }
        defer { reader.close() }
        cue(.move, "nothing is seized. Move ONLY \(which), for \(Int(seconds)) seconds", page)
        try? await Task.sleep(for: .seconds(seconds))
        cue(.stop, "stop", .pause)
        try? await Task.sleep(for: .seconds(3))
        let clear = movement.filter { $0.value >= clearMovement }
        guard Set(clear.keys.map(\.name)).count == 1, let name = clear.keys.first?.name else {
            Run.say(clear.isEmpty ? "no mouse moved; try again" : "more than one mouse moved; try again with one")
            return nil
        }
        Run.say("\(name) moved")
        return (name, Set(clear.keys.map(\.registryID)))
    }

    private static func movedMice(within seconds: Double) -> Set<UInt64> {
        guard let data = FileManager.default.contents(atPath: proofPath),
              let proof = try? JSONDecoder().decode(MovementProof.self, from: data)
        else { return [] }
        return proof.interfaces(within: seconds)
    }

    // MARK: - Simulated

    @MainActor
    private static func simulate(_ list: String) -> Int32 {
        typealias Usage = HIDInterface.Usage
        let mouse: Set<Usage> = [Usage(1, 2), Usage(1, 1)]
        let name = DeviceName(vendor: 0xFFFF, product: 1), other = DeviceName(vendor: 0xFFFF, product: 2)
        func device(_ usages: Set<Usage>) -> HIDInterface { HIDInterface(registryID: 1, name: name, location: 1, usages: usages) }
        let second = HIDInterface(registryID: 2, name: other, location: 2, usages: mouse.union([Usage(12, 1)]))
        let trackpad = HIDInterface(
            registryID: 3, name: DeviceName(vendor: 0, product: 0), location: 3, usages: mouse.union([Usage(13, 5)]))
        let known: [String: (all: [HIDInterface], moved: Set<UInt64>)] = [
            "keyboard": ([second, device([Usage(1, 6)])], [1, 2]),
            "keyboard-mouse": ([second, device(mouse.union([Usage(1, 6)]))], [1, 2]),
            "mouse-with-keys": ([second, device(mouse.union([Usage(12, 1)]))], [1, 2]),
            "only-mouse": ([device(mouse)], [1]),
            "mouse-and-trackpad": ([trackpad, device(mouse)], [1, 3]),
            "mouse-and-idle-receiver": ([second, device(mouse)], [1]),
            "second-mouse": ([second, device(mouse)], [1, 2]),
        ]
        let wanted = list.split(separator: ",").map(String.init)
        guard !wanted.isEmpty, wanted.allSatisfy({ known[$0] != nil }) else {
            Run.say("--simulate-devices takes a list of \(known.keys.sorted().joined(separator: ", "))")
            return ExitCode.usage
        }
        var allowed = 0
        for item in wanted {
            var line: [String: Any] = ["type": "simulated", "device": item]
            do throws(SeizeRefusal) {
                let attached = known[item] ?? ([], [])
                let staying = attached.all.first { $0.name != name }?.name
                line["wouldSeize"] = try SeizePolicy.interfaces(
                    of: name, staying: staying, moved: attached.moved, among: attached.all).count
                allowed += 1
            } catch { line["refused"] = error.rawValue }
            Run.write(line, to: STDOUT_FILENO)
        }
        Run.say("\(wanted.count - allowed) of \(wanted.count) refused; no device was opened")
        return allowed == 0 ? ExitCode.ok : ExitCode.failure
    }

    // MARK: - Child

    private enum HoldEnd { case parentGone, removed, gaveUp(String) }

    @MainActor
    private static func hold(_ order: HoldOrder, for parent: PeerToken) async -> Int32 {
        if order.once { alarm(UInt32(2 * answerTime)) }
        let ends = Inbox<HoldEnd>()
        let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        input.setEventHandler { MainActor.assumeIsolated { ends.send(.parentGone) } }
        input.resume()
        defer { input.cancel() }
        let death = DispatchSource.makeProcessSource(identifier: getppid(), eventMask: .exit, queue: .main)
        death.setEventHandler { MainActor.assumeIsolated { ends.send(.parentGone) } }
        death.resume()
        defer { death.cancel() }
        if order.isSimulated {
            Run.write(["ev": "seized"], to: STDOUT_FILENO)
            _ = await ends.next(within: answerTime)
            return ExitCode.ok
        }
        guard let seize = DeviceName(order.seize), let keep = DeviceName(order.keep) else { return ExitCode.usage }
        let moved = Set(order.moved), lid = Lid.isClosed
        func trouble() -> String? {
            if !OwnParent.isStill(parent) { return "the parent is gone" }
            if Lid.isClosed != lid { return "the lid was opened or closed" }
            let staying = try? SeizePolicy.stayingInterfaces(of: keep, moved: moved, among: HIDInterface.attached())
            return staying == nil ? "the mouse that stays is gone" : nil
        }
        let changes = DeviceChanges { if let why = trouble() { ends.send(.gaveUp(why)) } }
        defer { changes.stop() }
        var pending = 0
        func report() {
            if pending > 0 { Run.write(["ev": "moved", "by": pending], to: STDOUT_FILENO) }
            pending = 0
        }
        let reader: PointerReader
        do {
            reader = try PointerReader(
                SeizePolicy.interfaces(of: seize, staying: keep, moved: moved, among: HIDInterface.attached()),
                seize: true, whileAllowed: { trouble() == nil }
            ) { event in
                switch event {
                case .moved(_, let distance):
                    if pending == 0 {  // a mouse reports up to a thousand times a second
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { report() } }
                    }
                    pending += distance
                case .removed: ends.send(.removed)
                }
            }
        } catch PointerReader.Failure.refused(let code) {
            Run.write(["ev": "refused", "why": String(format: "0x%08x", UInt32(bitPattern: code))], to: STDOUT_FILENO)
            return ExitCode.failure
        } catch {
            Run.write(["ev": "notOpened", "why": "\(error)"], to: STDOUT_FILENO)
            return ExitCode.failure
        }
        if let why = trouble() {  // it may have happened between the check and the seizure
            reader.close()
            Run.write(["ev": "notOpened", "why": why], to: STDOUT_FILENO)
            return ExitCode.failure
        }
        Run.write(["ev": "seized"], to: STDOUT_FILENO)
        guard !order.once else {
            reader.close()
            return ExitCode.ok
        }
        let end = await ends.next(within: holdLimit)
        reader.close()
        report()
        switch end {
        case .parentGone: break
        case .removed: Run.write(["ev": "removed"], to: STDOUT_FILENO)
        case .gaveUp(let why): Run.write(["ev": "gaveUp", "why": why], to: STDOUT_FILENO)
        case nil: Run.write(["ev": "gaveUp", "why": "the time limit"], to: STDOUT_FILENO)
        }
        return ExitCode.ok
    }

    // MARK: - Gate

    @MainActor
    private static func measure(unplug: Bool) async -> Int32 {
        let texts = [variable, keepVariable].map { ProcessInfo.processInfo.environment[$0] ?? "" }
        let names = texts.map { DeviceName($0) }
        guard zip(texts, names).allSatisfy({ $0.isEmpty || $1 != nil }) else {
            Run.say("\(variable) and \(keepVariable) take <vendor>:<product>, four hexadecimal digits each")
            return ExitCode.usage
        }
        let all = HIDInterface.attached(), moved = movedMice(within: proofLimit)
        let count = SeizePolicy.deviceCount(moved: moved, among: all)
        var refused: String?, pair: Pair?, staying: [HIDInterface] = []
        if let seize = names[0], let keep = names[1] {
            do throws(SeizeRefusal) {
                _ = try SeizePolicy.interfaces(of: seize, staying: keep, moved: moved, among: all)
                staying = try SeizePolicy.stayingInterfaces(of: keep, moved: moved, among: all)
                pair = Pair(seize: seize, keep: keep, moved: moved)
                if count < 2 { refused = "\(seize) was not seen to move; repeat the passive run" }
            } catch { refused = "\(seize) must not be seized: \(error.rawValue)" }
        } else {
            refused = "\(variable) and \(keepVariable) do not name two mice"
        }
        let excuse = PointerExcuse()
        if unplug, let refused {
            Run.say(refused)
            return ExitCode.usage
        }
        if unplug, await isRadioAttached() { return ExitCode.failure }
        guard let log = GateLog(gate: "mouse-seize", settings: [:], planned: refused == nil && !unplug ? 2 : 1) else {
            return ExitCode.failure
        }
        // Exit actions run in reverse order, so this one comes after every child was killed.
        var watcher: HumanSentinel?
        Run.atExit { watcher?.ask { guide.show(.touched) } }
        guard let sentinel = await HumanSentinel.guardRun(tag: UInt64.random(in: 1...UInt64.max)) else {
            return ExitCode.notRun
        }
        watcher = sentinel
        sentinel.excusePointer { excuse.applies() }
        log.note("a touch of the trackpad is told from the held mouse only by the mark that macOS gives to events of touch "
            + "devices. That was never tried on this Mac. Without the mark a touch counts as a moved cursor: pointerMoved, no-go")
        guard refused == nil, let pair else {
            let why = refused ?? "no device"
            let trial = log.start(sub: "seize", preconditions: [:])
            await Task.yield()
            let metrics = ["deviceCount": Double(count)]
            trial.end(pass: false, metrics: metrics, notMeasured: unmeasured(metrics, why))
            log.finish()
            Run.say("untested: \(why); no device was opened")
            return ExitCode.failure
        }
        explainSounds(unplug: unplug)
        guide.show(.handsOff)
        guard await guide.appears() else {
            Run.say("the page is not on the screen, so no device was opened")
            return ExitCode.failure
        }
        try? await Task.sleep(for: .seconds(noticeTime))
        let listener: PointerReader
        do {
            listener = try PointerReader(staying, seize: false, whileAllowed: { guide.isOnScreen }) { _ in excuse.otherMoved() }
        } catch {
            Run.say("cannot listen to the mouse that stays: \(error)")
            return ExitCode.failure
        }
        defer { listener.close() }
        let passed: Bool
        if unplug {
            passed = await unplugTrial(pair, log)
        } else {
            guard let exits = await exitTrial(pair, log) else { return ExitCode.failure }
            let seizes = await seizeTrial(pair, Double(count), log, excuse)
            passed = exits && seizes
        }
        log.finish()
        cue(.done, passed ? "done: passed" : "done: not passed", unplug ? .allDone : .seizeDone)
        try? await Task.sleep(for: .seconds(4))  // the sound and the page end with this process
        return passed ? ExitCode.ok : ExitCode.failure
    }

    /// Needs nobody. Nil when macOS does not refuse the held device to another process: then no trial can
    /// show a release, and the person is not asked to move anything.
    @MainActor
    private static func exitTrial(_ pair: Pair, _ log: GateLog) async -> Bool? {
        let trial = log.start(sub: "releaseOnExit", preconditions: [:])
        func end(_ metrics: [String: Double], _ why: String) async {
            let missing = ["refusedWhileHeld", "releasedAfterExit"].filter { metrics[$0] == nil }
            await Task.yield()
            trial.end(pass: false, metrics: metrics, notMeasured: Dictionary(uniqueKeysWithValues: missing.map { ($0, why) }))
            Run.say(why)
        }
        let holder = SeizeHolder(pair.order(), log: log)
        guard let holder, await holder.next(within: answerTime) == .seized else {
            await holder?.dismiss()
            await end(["seized": 0], "the device was not seized")
            return false
        }
        var metrics = ["seized": 1.0]
        let (refused, why) = await refusesOthers(pair, log)
        metrics["refusedWhileHeld"] = refused
        holder.letGo()
        guard await holder.hasExited(within: answerTime) else {
            await holder.dismiss()
            await end(metrics, "the child did not exit")
            return false
        }
        guard refused == 1 else {
            await end(metrics, why)
            return nil
        }
        guard let released = await isReleased(pair, log) else {
            await end(metrics, "it is unknown whether the device was released")
            return false
        }
        if !released { trial.fail(["releasedAfterExit": 0]) }
        metrics["releasedAfterExit"] = released ? 1 : 0
        trial.end(pass: released, metrics: metrics, detail: ["second": why])
        return released
    }

    @MainActor
    private static func seizeTrial(
        _ pair: Pair, _ count: Double, _ log: GateLog, _ excuse: PointerExcuse
    ) async -> Bool {
        let trial = log.start(sub: "seize", preconditions: [:])
        let origin = NSEvent.mouseLocation
        var metrics = ["deviceCount": count], cursor = 0.0
        func end(_ pass: Bool, _ why: String = "") async -> Bool {
            if !pass { await Task.yield() }
            trial.end(pass: pass, metrics: metrics, notMeasured: unmeasured(metrics, why))
            if !why.isEmpty { Run.say(why) }
            return pass
        }
        /// The sentinel ends the run when the cursor moves, and knows whether another mouse did it. A movement
        /// that the sentinel did not see is a failure.
        func readCursor() async {
            let now = NSEvent.mouseLocation, distance = hypot(now.x - origin.x, now.y - origin.y)
            guard distance > cursor else { return }
            try? await Task.sleep(for: .seconds(1))
            if cursor == 0 { trial.fail(["systemCursorMovement": distance]) }
            cursor = distance
        }
        let holder = SeizeHolder(pair.order(), log: log)
        let answer = await holder?.next(within: answerTime)
        guard let holder, answer == .seized else {
            if case .refused = answer { trial.fail([:]) }  // macOS itself does not allow it
            await holder?.dismiss()
            return await end(false, answer.map { "\($0)" } ?? "no answer in time")
        }
        excuse.setHeld(true)
        func letGo() async {
            excuse.setHeld(false)
            await holder.end()
        }
        let (refused, second) = await refusesOthers(pair, log)
        metrics["refusedWhileHeld"] = refused
        guard refused == 1 else {
            await letGo()
            return await end(false, second)
        }
        cue(.move, "\(pair.seize) is seized. Move ONLY the second mouse, in wide circles, until the second sound", .circle)
        var moved = 0, told = false, stopped: SeizeHolder.Event?
        var least = Deadline(leastTime)
        let limit = Deadline(personTime)
        hold: while true {
            let event = await holder.next(within: moved == 0 ? limit.left : quietTime)
            if case .moved? = event {} else if event != nil { excuse.setHeld(false) }  // the mouse is free again
            await readCursor()
            switch event {
            case .moved(let distance):
                if moved == 0 { least = Deadline(leastTime) }
                moved += distance
                guard !told, moved >= enoughMovement, least.left <= 0 else { continue hold }
            case nil:
                if told || moved == 0 { break hold }
                if limit.left > 0 { continue hold }
            default:
                stopped = event
                break hold
            }
            told = true
            cue(.stop, "stop. Take the hand off every mouse until the third sound", .letGo)
        }
        // Nothing can be said about a seizure that was given up on purpose.
        if let stopped, stopped != .ended {
            await letGo()
            return await end(false, "given up: \(stopped)")
        }
        metrics["observedMovement"] = Double(moved)
        metrics["systemCursorMovement"] = cursor
        guard moved > 0, stopped == nil else {
            await letGo()
            return await end(false, moved > 0 ? "the child ended early" : "no movement was observed")
        }
        excuse.setHeld(false)  // from here on the mouse may rightly move the cursor
        holder.forceEnd()
        let released = await holder.hasExited(within: answerTime) ? await isReleased(pair, log) : false
        if released == false { trial.fail(["releasedAfterSigkill": 0]) }
        metrics["releasedAfterSigkill"] = released.map { $0 ? 1 : 0 }
        return await end(released == true && cursor == 0, released == nil ? "it is unknown whether the device was released" : "")
    }

    @MainActor
    private static func unplugTrial(_ pair: Pair, _ log: GateLog) async -> Bool {
        let trial = log.start(sub: "releaseOnUnplug", preconditions: [:])
        let changes = Inbox<Void>()
        let watch = DeviceChanges { changes.send(()) }
        defer { watch.stop() }
        func isAttached() -> Bool { HIDInterface.attached().contains { $0.name == pair.seize && $0.isMouse } }
        func becomes(attached: Bool) async -> Bool {
            let limit = Deadline(personTime)
            while isAttached() != attached {
                guard limit.left > 0, await changes.next(within: limit.left) != nil else { return isAttached() == attached }
            }
            return true
        }
        var metrics: [String: Double] = [:], missing: [String: String] = [:]
        func end(_ pass: Bool) async -> Bool {
            for metric in ["seized", "unplugged", "childEnded", "replugged", "releasedAfterReplug"] where metrics[metric] == nil {
                missing[metric] = "an earlier step did not happen"
            }
            await Task.yield()
            trial.end(pass: pass, metrics: metrics, notMeasured: missing)
            return pass
        }
        let holder = SeizeHolder(pair.order(), log: log)
        metrics["seized"] = await holder?.next(within: answerTime) == .seized ? 1 : 0
        guard let holder, metrics["seized"] == 1 else {
            await holder?.dismiss()
            return await end(false)
        }
        cue(.move, "\(pair.seize) is seized. Turn it over, then unplug it. Move no other mouse", .unplug)
        metrics["unplugged"] = await becomes(attached: false) ? 1 : 0
        guard metrics["unplugged"] == 1 else {
            await holder.end()
            return await end(false)
        }
        let childEnded = await holder.hasExited(within: answerTime)
        metrics["childEnded"] = childEnded ? 1 : 0
        if !childEnded {
            trial.fail(["childEnded": 0])
            await holder.dismiss()
        }
        cue(.stop, "unplugged. Leave it turned over, plug it in again, and touch no mouse until the third sound", .plugIn)
        metrics["replugged"] = await becomes(attached: true) ? 1 : 0
        guard metrics["replugged"] == 1 else { return await end(false) }
        let released = await isReleased(pair, log)
        metrics["releasedAfterReplug"] = released.map { $0 ? 1 : 0 }
        if released == false { trial.fail(["releasedAfterReplug": 0]) }
        return await end(childEnded && released == true)
    }

    private enum Probe { case seized, refused(String), unknown(String) }

    /// Another process tries to take the device now, and gives it back at once. No answer in time is unknown.
    @MainActor
    private static func probe(_ pair: Pair, _ log: GateLog) async -> Probe {
        guard let child = SeizeHolder(pair.order(once: true), log: log) else { return .unknown("the child did not start") }
        let answer = await child.next(within: answerTime)
        if await !child.hasExited(within: answerTime) { await child.dismiss() }
        return switch answer {
        case .seized: .seized
        case .refused(let code): .refused(code)
        case .notOpened(let why): .unknown(why)
        default: .unknown("no answer in time")
        }
    }

    /// 1 when macOS refuses the device to another process, 0 when it does not, nil when that is unknown.
    @MainActor
    private static func refusesOthers(_ pair: Pair, _ log: GateLog) async -> (Double?, String) {
        switch await probe(pair, log) {
        case .refused(let code): (1, "refused with " + code)
        case .seized: (0, "a second seizure is not refused, so a release cannot be shown")
        case .unknown(let why): (nil, "the second seizure was not judged: " + why)
        }
    }

    /// Nil when it is unknown.
    @MainActor
    private static func isReleased(_ pair: Pair, _ log: GateLog) async -> Bool? {
        let limit = Deadline(releaseTime)
        var last: Probe
        repeat {
            last = await probe(pair, log)
            if case .seized = last { return true }
        } while limit.left > 0
        if case .refused = last { return false }
        return nil
    }

    /// What `seize` must measure and `metrics` lacks.
    private static func unmeasured(_ metrics: [String: Double], _ why: String) -> [String: String] {
        let needed = ["observedMovement", "systemCursorMovement", "refusedWhileHeld", "releasedAfterSigkill"]
        return Dictionary(uniqueKeysWithValues: needed.filter { metrics[$0] == nil }.map { ($0, why) })
    }

    /// macOS sounds that are easy to tell apart: high, deep, and long.
    private enum Sound: String { case move = "Ping", stop = "Basso", done = "Glass" }

    /// The person looks at the mouse and the page, and not at the terminal.
    @MainActor
    private static func cue(_ sound: Sound, _ text: String, _ page: SeizePage) {
        Run.say(text)
        guide.show(page)
        if NSSound(named: sound.rawValue)?.play() != true { NSSound.beep() }
    }

    private static func explainSounds(unplug: Bool) {
        Run.say("first sound, high (Ping): " + (unplug ? "turn the second mouse over, then unplug it" : "move only the second mouse"))
        Run.say("second sound, deep (Basso): " + (unplug ? "plug it in again" : "stop, and take the hand off every mouse"))
        Run.say("third sound, long (Glass): done. Without it, the run was cut off and is repeated")
    }
}

/// Whether a movement of the cursor is shown not to come from the seized device.
private final class PointerExcuse: @unchecked Sendable {
    private static let around = 0.1
    private let condition = NSCondition()
    private var isHeld = false
    private var otherMovedAt = -Double.infinity

    func setHeld(_ held: Bool) {
        condition.withLock {
            isHeld = held
            condition.broadcast()
        }
    }

    func otherMoved() {
        condition.withLock {
            otherMovedAt = ProcessInfo.processInfo.systemUptime
            condition.broadcast()
        }
    }

    /// While the device is held, only a movement of the other mouse at the same time counts. Its report may
    /// arrive a little later than the event of the cursor.
    func applies() -> Bool {
        condition.withLock {
            let since = ProcessInfo.processInfo.systemUptime - Self.around, until = Date(timeIntervalSinceNow: Self.around)
            while isHeld && otherMovedAt < since {
                if !condition.wait(until: until) { return !isHeld || otherMovedAt >= since }
            }
            return true
        }
    }
}

private struct Pair {
    let seize: DeviceName
    /// The mouse that the person keeps.
    let keep: DeviceName
    /// What the passive run recorded. It is read once, so that the child cannot get another answer.
    let moved: Set<UInt64>

    func order(once: Bool = false) -> HoldOrder {
        HoldOrder(seize: "\(seize)", keep: "\(keep)", moved: moved.sorted(), once: once)
    }
}

/// What the child is told over its socket.
struct HoldOrder: Codable {
    let seize: String
    let keep: String
    let moved: [UInt64]
    let once: Bool
    var isSimulated = false

    /// Opens nothing; for the self-check.
    static let simulated = HoldOrder(seize: "", keep: "", moved: [], once: false, isSimulated: true)
}

private struct Deadline {
    private let end: Double

    init(_ seconds: Double) { end = ProcessInfo.processInfo.systemUptime + seconds }

    var left: Double { max(0, end - ProcessInfo.processInfo.systemUptime) }
}

/// Events in order, for one reader.
@MainActor
private final class Inbox<Event: Sendable> {
    private var waiting: [Event] = []
    private var reader: CheckedContinuation<Event?, Never>?
    private var generation = 0

    func send(_ event: Event) {
        guard let reader else { return waiting.append(event) }
        self.reader = nil
        reader.resume(returning: event)
    }

    /// Nil when nothing arrives in time.
    func next(within seconds: Double) async -> Event? {
        if !waiting.isEmpty { return waiting.removeFirst() }
        generation += 1
        let current = generation
        return await withCheckedContinuation { continuation in
            reader = continuation
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                MainActor.assumeIsolated {
                    guard current == self.generation, let reader = self.reader else { return }
                    self.reader = nil
                    reader.resume(returning: nil)
                }
            }
        }
    }
}

/// The child process that holds the device; see `SeizeGate.hold`.
@MainActor
final class SeizeHolder {
    /// `refused` is the answer of macOS; `notOpened` means that it was not asked.
    /// `gaveUp`: the child gave the device back on its own.
    enum Event: Equatable, Sendable { case seized, refused(String), notOpened(String), moved(Int), removed, gaveUp(String), ended }

    private(set) var exited = false
    private var child: OwnChild?
    /// The parent's end of the socket. The kernel closes it when this process dies.
    private var link: Int32 = -1
    private let output = Pipe()
    private let events = Inbox<Event>()
    private let exits = Inbox<Void>()
    private var pending = Data()
    private var source: (any DispatchSourceRead)?

    /// Nil also when the person cannot see the page.
    init?(_ order: HoldOrder, log: GateLog?) {
        var ends: [Int32] = [-1, -1]
        guard order.isSimulated || SeizeGate.guide.isOnScreen && !Run.attended,
              let data = try? JSONEncoder().encode(order), socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0
        else { return nil }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        link = ends[0]
        defer { close(ends[1]) }
        let source = DispatchSource.makeReadSource(fileDescriptor: output.fileHandleForReading.fileDescriptor, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { _ = self?.read() } }
        source.resume()
        self.source = source
        child = try? OwnChild.start(
            ["seize-gate", "--hold"], input: ends[1], output: output.fileHandleForWriting.fileDescriptor
        ) { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finish() } }
        }
        try? output.fileHandleForWriting.close()
        guard let child else {
            source.cancel()
            close(link)
            return nil
        }
        let own = dup(link)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = OwnParent.give(data, over: own)
            close(own)
        }
        log?.process(child.pid, role: .app)
        Run.atExit { self.forceEnd() }
    }

    func next(within seconds: Double) async -> Event? { await events.next(within: seconds) }

    /// Asks the child to give the device back and exit.
    func letGo() { shutdown(link, SHUT_RDWR) }

    func forceEnd() {
        if !exited { child?.forceEnd() }
    }

    /// Gives the device back, if need be by force.
    func end() async {
        letGo()
        if await !hasExited(within: 5) { await dismiss() }
    }

    /// Without this, a child that answers too late would still take the mouse.
    func dismiss() async {
        forceEnd()
        _ = await hasExited(within: 5)
    }

    func hasExited(within seconds: Double) async -> Bool {
        if !exited { _ = await exits.next(within: seconds) }
        return exited
    }

    @discardableResult
    private func read() -> Bool {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
        guard n > 0 else {
            source?.cancel()
            return false
        }
        pending.append(contentsOf: buffer[0..<n])
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            pending.removeSubrange(pending.startIndex...newline)
            guard let fields = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            switch fields["ev"] as? String {
            case "seized": events.send(.seized)
            case "refused": events.send(.refused(fields["why"] as? String ?? ""))
            case "notOpened": events.send(.notOpened(fields["why"] as? String ?? ""))
            case "moved": events.send(.moved(fields["by"] as? Int ?? 0))
            case "removed": events.send(.removed)
            case "gaveUp": events.send(.gaveUp(fields["why"] as? String ?? ""))
            default: break
            }
        }
        return true
    }

    /// The child is gone, so reading what it still said ends.
    private func finish() {
        while read() {}
        exited = true
        close(link)
        link = -1
        events.send(.ended)
        exits.send(())
    }
}
