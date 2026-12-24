import CoreGraphics
import Foundation
@_spi(PermitMint) import SeatCore
import Synchronization
import Testing
@testable import CDPDriver

/// The windowless browser for the tests that need a real one; nil skips them.
let headlessShell = ProcessInfo.processInfo.environment["POLY_HEADLESS_SHELL"]

struct LiveClock: EngineClock {
    private let origin = ContinuousClock.now

    var now: Moment { Moment(sinceOrigin: ContinuousClock.now - origin) }

    func sleep(until deadline: Moment) async throws {
        try await Task.sleep(until: origin + deadline.sinceOrigin, clock: .continuous)
    }
}

/// The whole driver against a real browser. Runs only when POLY_HEADLESS_SHELL names a
/// chrome-headless-shell, a build of Chrome that has no windows at all. It proves protocol facts,
/// not that anything works in a covered window.
@Suite(.serialized, .enabled(if: headlessShell != nil))
struct HeadlessTests {
    /// One browser with its own profile and one page.
    final class Live: Sendable {
        let directory: URL
        let clock = LiveClock()
        let host: BrowserHost
        let driver: BrowserDriver
        let window: WindowRef
        private let process: Process

        init(html: String, verdicts: BrowserVerdicts = Fixture.dragOnly, switches: [String] = []) async throws {
            directory = URL.temporaryDirectory.appending(path: "polypointer-headless-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let page = directory.appending(path: "page.html")
            try Data(html.utf8).write(to: page)
            try Data("<p>second page".utf8).write(to: directory.appending(path: "second.html"))
            let process = Process()
            self.process = process
            let launcher = FakeLauncher { arguments in
                process.executableURL = URL(filePath: headlessShell!)
                process.arguments = arguments + switches
                process.standardError = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                try process.run()
                return process.processIdentifier
            }
            let host = BrowserHost(
                profile: BrowserProfile(directory: directory.appending(path: "profile"))!, verdicts: verdicts,
                launcher: launcher, opener: LoopbackSocketOpener(clock: clock), clock: clock
            )
            self.host = host
            let pid = try await within(30) { try await host.open(for: .person) }
            window = WindowRef(pid: pid, windowID: 1)
            let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            let link = try #require(host.link(for: pid)), clock = clock
            try await within {
                let deadline = clock.now + .seconds(5), pages = try await link.pages(until: deadline)
                try #require(pages.count == 1, "the browser starts with one window")
                let connection = try await link.connect(until: deadline)
                defer { connection.close() }
                let session = try await BrowserLink.attach(pages[0].target, on: connection, until: deadline)
                _ = try await connection.call("Page.navigate", ["url": .string(page.absoluteString)], session: session, until: deadline)
            }
            driver = BrowserDriver(host: host, windows: FakeWindows([BrowserWindow(id: 1, frame: frame, title: nil)]))
            do {
                try await wait(for: "ready")
            } catch {
                try await finish()
                throw error
            }
        }

        func wait(for text: String) async throws {
            _ = try await within { [driver, window] in try await driver.waitFor(Condition(.textPresent, text: text)!, in: window) }
        }

        func element(_ label: String) async throws -> PageElement {
            let seen = try await within { [driver, window] in try await driver.observe(window) }
            return try #require(seen.elements.first { $0.label == label }, "\(label)")
        }

        func perform(_ intent: Intent, validity: FakeValidity = FakeValidity()) async throws -> Result<Delivery, ActionError> {
            let result: Result<Delivery, ActionError> = try await within(20) { [driver, window, clock] in
                let permit = ActionPermit(
                    seat: Fixture.seat, window: window, guardPlan: .verifyOnly, epoch: 0,
                    deadline: clock.now + .seconds(10), validity: validity
                )
                do throws(ActionError) {
                    return .success(try await driver.perform(intent, permit: permit))
                } catch {
                    return .failure(error)
                }
            }
            try await within { [driver] in await driver.releaseAll(seat: Fixture.seat) }
            return result
        }

        /// Evaluates in the world of the page, as the page itself would see it.
        func page(_ expression: String) async throws -> String {
            let link = try #require(host.link(for: window.pid))
            let deadline = clock.now + .seconds(5)
            return try await within {
                let connection = try await link.connect(until: deadline)
                defer { connection.close() }
                let target = try #require(try await link.pages(until: deadline).first?.target)
                let session = try await BrowserLink.attach(target, on: connection, until: deadline)
                let answer = try await connection.call(
                    "Runtime.evaluate", ["expression": .string("String(\(expression))"), "returnByValue": true],
                    session: session, until: deadline
                )
                return answer["result"]?["value"]?.string ?? "nothing"
            }
        }

        /// Ends the browser through the protocol and removes only what this test created.
        func finish() async throws {
            let (exits, exited) = AsyncStream.makeStream(of: Void.self)
            process.terminationHandler = { _ in exited.finish() }
            if !process.isRunning { exited.finish() }
            await host.close()
            try await within { for await _ in exits {} }
            #expect(!process.isRunning)
            try FileManager.default.removeItem(at: directory)
        }
    }

    private static let board = """
        <!doctype html><meta charset=utf-8><title>Board</title><body style="margin:0;height:3000px">
        <style>body>*{position:absolute}</style>
        <p style="left:600px;top:0">ready</p>
        <button id=save style="left:10px;top:10px" onclick="out.textContent='saved'">Save</button>
        <button style="left:110px;top:10px">Idle</button>
        <button style="left:200px;top:10px" onclick="location.href='second.html'">Leave</button>
        <p id=out style="left:300px;top:0"></p>
        <input aria-label=name value="abc" style="left:10px;top:60px">
        <div contenteditable role=textbox aria-label=note style="left:200px;top:60px;width:200px">hi</div>
        <input type=password aria-label=secret value="hunter2" style="left:10px;top:90px">
        <div id=card draggable=true style="left:10px;top:150px;width:100px;height:50px">card</div>
        <div style="left:10px;top:220px;width:100px;height:50px">fixed</div>
        <div id=zone style="left:300px;top:150px;width:200px;height:150px">empty zone</div>
        <iframe title=inner srcdoc="<button>inside</button>" style="left:550px;top:150px;width:200px;height:100px"></iframe>
        <button style="top:2500px" onclick="out.textContent='far away'">Far</button>
        <script>
        window.log=[];
        for(const type of ['mousedown','mouseup','click','dragstart','dragenter','dragover','drop','dragend'])
          addEventListener(type,e=>{if(e.isTrusted)log.push(type+'@'+(e.target.id||e.target.nodeName))},true);
        card.ondragstart=e=>e.dataTransfer.setData('text/plain','한글 👍🏽');
        zone.ondragover=e=>e.preventDefault();
        zone.ondrop=e=>{e.preventDefault();zone.textContent='got '+e.dataTransfer.getData('text/plain')};
        // A hostile page replaces what a careless reader would call.
        Element.prototype.getBoundingClientRect=()=>({x:0,y:0,width:1,height:1});
        document.elementFromPoint=()=>document.body;JSON.stringify=()=>'"fake"';
        </script>
        """

    private static func withBoard(_ body: (Live) async throws -> Void) async throws {
        let live = try await Live(html: board)
        do {
            try await body(live)
        } catch {
            try await live.finish()
            throw error
        }
        try await live.finish()
    }

    @Test func clicksAreProvenByWhatThePageDid() async throws {
        try await Self.withBoard { live in
            let save = try await live.element("Save")
            let saved = Condition(.textPresent, text: "saved")!
            #expect(try await live.perform(.click(.element(save.ref), expect: saved)).isVerified)
            // The second click changes nothing: the text was there already.
            let again = try await live.perform(.click(.element(save.ref), expect: saved))
            #expect(again.isUnverified, "\(again.text)")
            let idle = try await live.element("Idle")
            #expect(try await live.perform(.click(.element(idle.ref))).isUnverified)
            let far = try await live.element("Far")
            let away = Condition(.textPresent, text: "far away")
            #expect(try await live.perform(.click(.element(far.ref), expect: away)).isVerified)
            _ = try await live.page("out.textContent=''")
            // The same change, but nobody said to expect it there.
            #expect(try await live.perform(.click(.element(far.ref))).isUnverified)
            #expect(try await live.page("out.textContent") == "far away")
        }
    }

    @Test func pointsAreWindowPoints() async throws {
        try await Self.withBoard { live in
            let frame = try #require(try await live.element("Save").frame)
            let target = Target.point(WindowPoint(x: frame.midX, y: frame.midY))
            let signals = try #require(await live.driver.signals(for: target, in: live.window))
            #expect(signals.label == "Save")
            #expect(try await live.perform(.click(target, expect: Condition(.textPresent, text: "saved"))).isVerified)
            #expect(try await live.page("out.textContent") == "saved")
        }
    }

    @Test func aClickThatNavigatesIsUncertain() async throws {
        try await Self.withBoard { live in
            let leave = try await live.element("Leave")
            let result = try await live.perform(.click(.element(leave.ref)))
            #expect(result.isUncertain, "\(result.text)")
            try await live.wait(for: "second page")
            #expect(try await live.perform(.click(.element(leave.ref))).error == .notDispatched(.staleElement))
        }
    }

    @Test func textIsInsertedExactly() async throws {
        try await Self.withBoard { live in
            let name = try await live.element("name")
            let decomposed = "한글".decomposedStringWithCanonicalMapping
            for text in ["조합 끝난 한글", decomposed, "👩‍👩‍👧‍👦👍🏽é"] {
                let result = try await live.perform(.typeText(text, into: .element(name.ref)))
                #expect(result.isVerified, "\(result.text)")
            }
            #expect(try await live.page("document.querySelector('input').value").contains("👩‍👩‍👧‍👦👍🏽é"))
            let note = try await live.element("note")
            #expect(try await live.perform(.typeText("더 ", into: .element(note.ref))).isVerified)
            #expect(try await live.perform(.typeText("그리고", into: nil)).isVerified)
        }
    }

    @Test func passwordsAreNeitherReadNorTyped() async throws {
        try await Self.withBoard { live in
            let secret = try await live.element("secret")
            #expect(secret.isSecure && secret.value == nil)
            #expect(try await live.perform(.typeText("x", into: .element(secret.ref))).error == .notDispatched(.unsupported))
            _ = try await live.page("document.querySelector('[type=password]').type='text'")
            let shown = try await live.element("secret")
            #expect(shown.isSecure && shown.value == nil)
            _ = try await live.page("document.querySelector('[aria-label=secret]').focus()")
            #expect(try await live.perform(.pressKey(KeyPress(key: "a"))).error == .notDispatched(.unsupported))
            #expect(try await live.page("document.querySelector('[aria-label=secret]').value") == "hunter2")
        }
    }

    @Test func keysAndScrollingAreProven() async throws {
        try await Self.withBoard { live in
            _ = try await live.page("document.querySelector('input').focus()")
            #expect(try await live.perform(.pressKey(KeyPress(key: "x"))).isVerified)
            #expect(try await live.perform(.pressKey(KeyPress(key: "a", modifiers: [.command]))).isVerified)
            #expect(try await live.perform(.typeText("새 값", into: nil)).isVerified)
            #expect(try await live.page("document.querySelector('input').value") == "새 값")
            let middle = Target.point(WindowPoint(x: 400, y: 450))
            #expect(try await live.perform(.scroll(middle, dx: 0, dy: 200)).isVerified)
            #expect(try await live.perform(.scroll(middle, dx: 0, dy: -5000)).isVerified)
            #expect(try await live.perform(.scroll(middle, dx: 0, dy: -100)).isUnverified)
        }
    }

    @Test func dragsDropTheirPayload() async throws {
        try await Self.withBoard { live in
            let card = try await live.element("card"), zone = try await live.element("empty zone")
            let result = try await live.perform(.drag(from: .element(card.ref), to: .element(zone.ref), kind: .html5))
            #expect(result.isVerified, "\(result.text)")
            #expect(try await live.page("zone.textContent") == "got 한글 👍🏽")
            let fixed = try await live.element("fixed"), filled = try await live.element("got 한글 👍🏽")
            let refused = try await live.perform(.drag(from: .element(fixed.ref), to: .element(filled.ref), kind: .html5))
            #expect(refused.error == .notDispatched(.unsupported))
            // A place that accepts no drop gets none, and nothing claims otherwise.
            let nowhere = try await live.perform(.drag(from: .element(card.ref), to: .element(fixed.ref), kind: .html5))
            #expect(nowhere.isUnverified, "\(nowhere.text)")
        }
    }

    @Test func aDragStoppedAtAnyEventNeverDrops() async throws {
        try await Self.withBoard { live in
            let card = try await live.element("card"), zone = try await live.element("empty zone")
            let intent = Intent.drag(from: .element(card.ref), to: .element(zone.ref), kind: .html5)
            // Move, press, two moves, enter and over come before the drop, which is event 7.
            for stop in 1...7 {
                _ = try await live.page("log.length=0")
                let result = try await live.perform(intent, validity: FakeValidity { $0 >= stop ? .stopped : nil })
                #expect(result.error == .stopped)
                let log = try await live.page("log.join(' ')")
                #expect(!log.contains("drop") && !log.contains("click@card"), "stop at \(stop): \(log)")
                #expect(try await live.page("zone.textContent") == "empty zone")
            }
            // The page is not left inside a drag.
            #expect(try await live.perform(intent).isVerified)
        }
    }

    @Test func aLostConnectionIsRepairedByTheRelease() async throws {
        try await Self.withBoard { live in
            let card = try await live.element("card"), zone = try await live.element("empty zone")
            let page = try await live.driver.page(of: live.window, rebinding: false, until: live.clock.now + .seconds(5))
            let result = try await live.perform(
                .drag(from: .element(card.ref), to: .element(zone.ref), kind: .html5),
                validity: FakeValidity { if $0 == 6 { page.connection.close() }; return nil }
            )
            #expect(result.isUncertain, "\(result.text)")
            #expect(try await live.page("log.includes('drop@zone')") == "false")
            let save = try await live.element("Save")
            #expect(try await live.perform(.click(.element(save.ref), expect: Condition(.textPresent, text: "saved"))).isVerified)
        }
    }

    @Test func aFloodingPageBreaksOnlyItsOwnDrag() async throws {
        try await Self.withBoard { live in
            let card = try await live.element("card"), zone = try await live.element("empty zone")
            _ = try await live.page("card.ondragstart=e=>e.dataTransfer.setData('text/plain','z'.repeat(20<<20))")
            let intent = Intent.drag(from: .element(card.ref), to: .element(zone.ref), kind: .html5)
            #expect(try await live.perform(intent).isUncertain)
            #expect(try await live.page("log.includes('drop@zone')") == "false")
            _ = try await live.page("document.title='x'.repeat(1<<20)")
            _ = try await live.page("card.ondragstart=e=>e.dataTransfer.setData('text/plain','small')")
            let again = try await live.element("card"), empty = try await live.element("empty zone")
            #expect(try await live.perform(.drag(from: .element(again.ref), to: .element(empty.ref), kind: .html5)).isVerified)
        }
    }

    @Test func framesAreLeftAlone() async throws {
        try await Self.withBoard { live in
            #expect(try await live.perform(.click(.point(WindowPoint(x: 650, y: 200)))).error == .notDispatched(.unsupported))
            _ = try await live.page("document.querySelector('iframe').contentDocument.querySelector('button').focus()")
            #expect(try await live.perform(.typeText("x", into: nil)).error == .notDispatched(.unsupported))
        }
    }

    @Test func aCrashEndsTheActionAtOnce() async throws {
        try await Self.withBoard { live in
            let save = try await live.element("Save")
            let page = try await live.driver.page(of: live.window, rebinding: false, until: live.clock.now + .seconds(5))
            let result = try await live.perform(
                .click(.element(save.ref)), validity: FakeValidity { if $0 == 2 { _ = page.send("Page.crash") }; return nil }
            )
            #expect(result.isUncertain, "\(result.text)")
        }
    }

    @Test func scriptsThatHearAClickAreFound() async throws {
        let live = try await Live(html: """
            <!doctype html><title>Handlers</title><p>ready</p><input aria-label=plain>
            <input aria-label=inline onclick="1"><div id=own role=textfield aria-label=own>x</div>
            <div id=outer><input aria-label=nested></div><input id=foc aria-label=focused><input type=checkbox id=chk aria-label=checked>
            <input id=typed aria-label=typed><form id=away></form><button form=away aria-label=sent>s</button>
            <details ontoggle="0"><summary>folded</summary></details><label id=lab for=named>caption</label><input id=named aria-label=named><div contenteditable aria-label=around><b id=inner>x</b></div>
            <script>own.addEventListener('pointerdown',()=>{});outer.onmousedown=()=>{};foc.onfocus=()=>{};chk.onchange=()=>{};typed.oninput=()=>{};away.onsubmit=()=>false;lab.onclick=()=>{};inner.onclick=()=>{};
            window.addEventListener('keydown',()=>{})</script>
            """)
        func handlers(_ label: String) async throws -> ElementSignals.ClickHandlers? {
            let ref = try await live.element(label).ref
            return await live.driver.signals(for: .element(ref), in: live.window)?.clickHandlers
        }
        do {
            for (label, expected) in [
                ("plain", ElementSignals.ClickHandlers.none), ("inline", .onElement), ("own", .onElement), ("nested", .onAncestor),
                ("focused", .onElement), ("checked", .onElement), ("typed", .none), ("sent", .onAncestor), ("named", .onAncestor), ("folded", .onAncestor),
                ("around", .onElement),
            ] {
                #expect(try await handlers(label) == expected, "\(label)")
            }
            _ = try await live.page("window.addEventListener('click',()=>{},{capture:true,passive:true})")
            #expect(try await handlers("plain") == .onAncestor, "a listener at the window")
        } catch {
            try await live.finish()
            throw error
        }
        try await live.finish()
    }
}
