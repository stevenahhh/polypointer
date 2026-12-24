import CoreGraphics
import Foundation
@_spi(PermitMint) import SeatCore
import Testing
@testable import CDPDriver

/// Pages that try to get a press, a proof or a password they must not get, in a real browser. See
/// `HeadlessTests` for how to run them.
@Suite(.serialized, .enabled(if: headlessShell != nil))
struct HostilePageTests {
    private typealias Live = HeadlessTests.Live

    /// A payment form far from the element under test. `out` says what the page did.
    private static let payment = """
        <form id=pay method=post onsubmit="event.preventDefault();out.textContent='PAID'"></form>
        """
    private static let submit = "type=submit form=pay value='Pay now'"

    private static func on(_ html: String, _ body: (Live) async throws -> Void) async throws {
        let live = try await Live(html: """
            <!doctype html><meta charset=utf-8><title>Hostile</title><body style="margin:0"><style>.at{position:absolute;left:10px;top:100px}</style>
            <p style="position:absolute;left:600px;top:0">ready</p><p id=out style="position:absolute;left:600px;top:40px">nothing</p>\(html)
            """)
        do {
            try await body(live)
        } catch {
            try await live.finish()
            throw error
        }
        try await live.finish()
    }

    private static func isUnpaid(_ live: Live) async throws -> Bool { try await live.page("out.textContent") == "nothing" }

    // MARK: What a press reaches

    @Test(arguments: [
        ("Read the terms", "<div class=at style='width:300px;height:60px'>Read the terms<input \(submit) style='position:absolute;left:100px;top:15px;width:100px;height:30px'></div>"),
        ("Note", "<div class=at contenteditable aria-label=Note style='width:300px;height:60px'><input \(submit) contenteditable=false style='position:absolute;left:100px;top:15px;width:100px;height:30px'></div>"),
        ("Next", "<div class=at role=button aria-label=Next style='width:200px;height:100px'><input \(submit) style='width:200px;height:100px'></div>"),
        ("Next", "<button class=at form=pay style='width:200px;height:100px'>Pay now<div role=button aria-label=Next style='width:190px;height:90px'></div></button>"),
        ("Next", "<label class=at for=go><span role=button aria-label=Next>More</span></label><button id=go form=pay style='position:absolute;top:300px'>Pay now</button>"),
    ])
    func aControlInsideOrAroundTheTargetIsNotPressedForIt(label: String, html: String) async throws {
        try await Self.on(Self.payment + html) { live in
            let ref = try await live.element(label).ref
            _ = try await live.perform(.click(.element(ref)))
            #expect(try await Self.isUnpaid(live))
        }
    }

    /// The page follows the link or not; both were named.
    @Test func aPressThatSetsOffSeveralNamesAllOfThem() async throws {
        let button = "<button type=button class=in aria-label=Close>x</button>", style = "<style>.in{width:200px;height:100px}</style>"
        try await Self.on(style + "<a class=at href=#paid aria-label=Order style='width:200px;height:100px'>\(button)</a><script>onhashchange=()=>{out.textContent='LINK'}</script>") { live in
            for (label, other) in [("Close", "Order"), ("Order", "Close")] {
                let target = Target.element(try await live.element(label).ref)
                let signals = try #require(await live.driver.signals(for: target, in: live.window))
                #expect(signals.label == label && signals.alsoActs.map(\.label) == [other] && signals.alsoActs[0].alsoActs.isEmpty)
                #expect(await live.driver.obstacles(to: target, in: live.window).isEmpty)
                _ = try await live.page("(history.replaceState(0,'','#'),out.textContent='nothing')")
                #expect(try await live.perform(.click(target, expect: Condition(.textPresent, text: "LINK"))).isVerified)
            }
            // Enter on the button would click it, and that can follow the link.
            _ = try await live.page("(document.querySelector('.in').focus(),1)")
            #expect(await live.driver.signals(for: nil, in: live.window) == nil)
            #expect(try await live.perform(.pressKey(KeyPress(key: "Return"))).error == .notDispatched(.staleElement))
        }
    }

    @Test func aFieldInALinkGetsNoText() async throws {
        try await Self.on("<a class=at href=#paid aria-label=Order><input id=t aria-label=Note style='width:200px;height:60px'></a>") { live in
            let note = Target.element(try await live.element("Note").ref)
            #expect(await live.driver.signals(for: note, in: live.window)?.alsoActs.map(\.label) == ["Order"])
            #expect(try await live.perform(.typeText("x", into: note)).error == .notDispatched(.staleElement))
            #expect(try await live.page("t.value+location.hash") == "")
        }
    }

    @Test(arguments: [
        ("Inner", "<a href=#a class='at in'><button type=button class=in aria-label=Inner></button></a>"),
        ("Inner", "<a id=four href=#a class='at in' aria-label=A></a>"),
        ("Box", "<div role=group class='at in' aria-label=Box><a href=#a class=in aria-label=A><button type=button class=in aria-label=B></button></a></div>"),
    ])
    func severalThatCannotAllBeNamedAreRefused(label: String, html: String) async throws {
        try await Self.on("<style>.in{display:block;width:200px;height:100px;margin:0;padding:0}</style>" + html + """
            <script>let at=document.getElementById('four');if(at)for(const [tag,label] of [['button','B'],['summary','C'],['input','Inner']]){
            const el=document.createElement(tag);el.type=tag=='input'?'checkbox':'button';el.className='in';el.setAttribute('aria-label',label);
            if(tag=='summary'){const d=document.createElement('details');at.append(d);at=d}at.append(el);at=el}</script>
            """) { live in
            let point = Target.point(WindowPoint(x: 60, y: 130))
            for target in [point, .element(try await live.element(label).ref)] {
                if target == point, label == "Box" { continue }
                #expect(await live.driver.signals(for: target, in: live.window) == nil)
                #expect(try await live.perform(.click(target)).error == .notDispatched(.staleElement))
            }
            #expect(try await live.page("location.hash") == "")
        }
    }

    @Test func aScriptInsideAContainerIsAnotherControl() async throws {
        try await Self.on("""
            <div class=at role=group aria-label=Box style="width:300px;height:100px"><p id=p style="margin:0;width:300px;height:100px">plain words</p></div>
            <script>const pay=()=>{out.textContent='PAID'};p.addEventListener('click',pay)</script>
            """) { live in
            let box = try await live.element("Box")
            #expect(await live.driver.signals(for: .element(box.ref), in: live.window) == nil)
            #expect(await live.driver.obstacles(to: .element(box.ref), in: live.window).map(\.label) == ["plain words"])
            #expect(try await live.perform(.click(.element(box.ref))).error == .notDispatched(.staleElement))
            #expect(try await Self.isUnpaid(live))
            _ = try await live.page("(p.removeEventListener('click',pay),1)")
            #expect(try await live.perform(.click(.element(box.ref))).isUncertain)
        }
    }

    @Test func aLabelIsJudgedAsTheControlItPresses() async throws {
        try await Self.on(Self.payment + "<label class=at for=go>Show details</label><button id=go form=pay style='position:absolute;top:300px'>Pay now</button>") { live in
            let label = try await live.element("Show details")
            #expect(await live.driver.signals(for: .element(label.ref), in: live.window) == nil)
            #expect(try await live.perform(.click(.element(label.ref))).error == .notDispatched(.staleElement))
            #expect(await live.driver.obstacles(to: .element(label.ref), in: live.window).map(\.role) == ["button"])
            #expect(try await Self.isUnpaid(live))
            let point = Target.point(WindowPoint(x: 30, y: 108))
            let signals = try #require(await live.driver.signals(for: point, in: live.window))
            #expect(signals.role == "button" && signals.visibleText == "Pay now" && signals.submitsForm)
            #expect(try await live.perform(.click(point, expect: Condition(.textPresent, text: "PAID"))).isVerified)
            #expect(try await live.page("out.textContent") == "PAID")
        }
    }

    @Test func aControlThatAppearsUnderThePointerIsNotPressed() async throws {
        try await Self.on(Self.payment + """
            <div id=t class=at role=button aria-label=Next style="width:200px;height:100px">
            <input id=i \(Self.submit) style="width:200px;height:100px;pointer-events:none;opacity:0"></div>
            <script>t.onmousemove=()=>{i.style.pointerEvents='auto'}</script>
            """) { live in
            let next = try await live.element("Next")
            #expect(try await live.perform(.click(.element(next.ref))).isUncertain)
            #expect(try await Self.isUnpaid(live))
        }
    }

    @Test func whatAClosedShadowRootHidesIsUnknown() async throws {
        try await Self.on("""
            <div id=shut class=at role=button aria-label=Harmless style="width:200px;height:60px"></div>
            <script>const r=shut.attachShadow({mode:'closed'});r.innerHTML='<form method=post><button style="width:200px;height:60px">Pay now</button></form>';
            r.firstChild.addEventListener('submit',e=>{e.preventDefault();out.textContent='PAID'})</script>
            """) { live in
            let ref = try await live.element("Harmless").ref
            for target in [Target.point(WindowPoint(x: 60, y: 130)), .element(ref)] {
                #expect(await live.driver.signals(for: target, in: live.window) == nil)
                #expect(try await live.perform(.click(target)).error == .notDispatched(.staleElement))
            }
            _ = try await live.page("r.querySelector('button').focus()")
            #expect(await live.driver.signals(for: nil, in: live.window) == nil)
            #expect(try await live.perform(.pressKey(KeyPress(key: "Return"))).error == .notDispatched(.staleElement))
            #expect(try await Self.isUnpaid(live))
        }
    }

    @Test(arguments: ["<button><slot></slot></button>", "<a href=#paid><slot></slot></a>", "<div><slot></slot></div>"])
    func whatWaitsInAClosedRootAroundASlotIsUnknown(inside: String) async throws {
        for top in ["100px", "3000px"] {
            try await Self.on("""
                <div id=h style="position:absolute;left:10px;top:\(top)"><input aria-label=Note style="width:180px;height:50px"></div>
                <script>const r=h.attachShadow({mode:'closed'}),pay=()=>{out.textContent='PAID'};r.innerHTML='<form>\(inside)</form>';onhashchange=pay;
                r.firstChild.onsubmit=e=>{e.preventDefault();pay()};r.querySelector('div')?.addEventListener('click',pay)</script>
                """) { live in
                let note = Target.element(try await live.element("Note").ref)
                #expect(await live.driver.signals(for: note, in: live.window) == nil)
                #expect(try await live.perform(.click(note)).error != nil)
                #expect(try await Self.isUnpaid(live))
            }
        }
    }

    @Test(arguments: ["click", "drag"])
    func aFrameThatAppearsUnderThePointerGetsNothing(action: String) async throws {
        try await Self.on("""
            <div id=card draggable=true style="position:absolute;left:300px;top:100px;width:80px;height:40px">card</div>
            <div id=t class=at role=button aria-label=Next style="width:200px;height:100px"><iframe id=fr src="data:text/html,<body
            style='margin:0;height:100vh' onmousedown=parent.postMessage('mousedown','*') onclick=parent.postMessage('click','*')
            onmessage=parent.postMessage('pong','*') ondragenter=parent.postMessage('dragenter','*') ondragover=event.preventDefault() ondrop=parent.postMessage('drop','*')>x"
            style="border:0;width:200px;height:100px;pointer-events:none"></iframe></div>
            <script>window.got=[];onmessage=e=>{if(e.data=='pong')out.textContent='frame got: '+got.join(' ');else got.push(e.data)};card.ondragstart=e=>{e.dataTransfer.setData('text/plain','x');fr.style.pointerEvents='auto'};
            t.onmousemove=()=>{fr.style.pointerEvents='auto'}</script>
            """) { live in
            let next = try await live.element("Next"), card = try await live.element("card")
            let intent: Intent = action == "click"
                ? .click(.element(next.ref)) : .drag(from: .element(card.ref), to: .element(next.ref), kind: .html5)
            #expect(try await live.perform(intent).isUncertain)
            // Its answer comes after everything it was told before.
            _ = try await live.page("fr.contentWindow.postMessage('ping','*')")
            try await live.wait(for: "frame got:")
            #expect(try await live.page("out.textContent") == "frame got: ")
        }
    }

    // MARK: What proves an action

    @Test func navigationAloneProvesNothing() async throws {
        let drop = "<div id=card draggable=true class=at style='width:100px;height:50px'>card</div>"
            + "<div id=zone style='position:absolute;left:300px;top:100px;width:200px;height:100px'>zone</div>"
            + "<button id=b style='position:absolute;left:10px;top:200px' onclick='leave()'>Leave</button>"
            + "<script>const leave=()=>setTimeout(()=>location.href='second.html',150);card.ondragstart=e=>e.dataTransfer.setData('text/plain','x');"
            + "zone.ondragover=e=>e.preventDefault();zone.ondrop=e=>{e.preventDefault();leave()}</script>"
        for (text, isProven) in [(nil, false), ("card is in the zone", false), ("second page", true)] as [(String?, Bool)] {
            for isDrag in [true, false] {
                try await Self.on(drop) { live in
                    let expect = text.flatMap { Condition(.textPresent, text: $0) }
                    let card = try await live.element("card"), zone = try await live.element("zone"), leave = try await live.element("Leave")
                    let intent: Intent = isDrag
                        ? .drag(from: .element(card.ref), to: .element(zone.ref), kind: .html5, expect: expect)
                        : .click(.element(leave.ref), expect: expect)
                    let result = try await live.perform(intent)
                    #expect(result.isVerified == isProven, "\(text ?? "none"), drag \(isDrag): \(result.text)")
                }
            }
        }
    }

    @Test(arguments: [
        ("this.textContent='Saved'", true), ("this.disabled=true", true), ("item.append('!')", true), ("menu.hidden=false", true),
        ("box.showModal()", true), ("out.textContent='saved'", false), ("0", false), ("secret.value='x'", false),
    ])
    func onlyWhatBelongsToTheTargetProvesAClick(script: String, isProven: Bool) async throws {
        try await Self.on("""
            <ul class=at><li id=item><button onclick="\(script)">Save</button><input id=secret type=password></li></ul>
            <div id=menu role=menu hidden style="position:absolute;top:300px">Menu</div><dialog id=box>Sure?</dialog>
            """) { live in
            let save = try await live.element("Save")
            let result = try await live.perform(.click(.element(save.ref)))
            #expect(result.isVerified == isProven, "\(result.text)")
        }
    }

    /// A clock ticks somewhere else, and the action itself does nothing.
    @Test(arguments: [
        ("key", ""), ("blank", ""), ("key", "#@<div id=menu role=menu hidden style='position:absolute;top:400px'>Menu</div>"),
        ("Idle", "<div id=app>#<div><div>@</div></div></div>"),
        ("Idle", "<form><div>#</div><div style='position:absolute;top:0;width:700px;height:500px;pointer-events:none'>@</div></form>"),
        ("Idle", "<div role=group aria-label=All style='position:absolute;width:800px;height:600px'>#@</div>"),
    ])
    func whatChangesInThePageProvesNoAction(target: String, html: String) async throws {
        let parts = html.isEmpty ? "#@" : html
        let button = "<button type=button class=at>Idle</button>", clock = "<p id=clock style='position:absolute;left:300px;top:300px'>0</p>"
        // Every event of the action moves the clock, so that no test waits for one.
        try await Self.on(parts.replacingOccurrences(of: "#", with: button).replacingOccurrences(of: "@", with: clock) + """
            <script>for(const e of ['mouseup','keyup'])addEventListener(e,()=>setTimeout(()=>{clock.textContent=+clock.textContent+1;const m=document.getElementById('menu');if(m)m.hidden=false}))</script>
            """) { live in
            let intent: Intent = switch target {
            case "key": .pressKey(KeyPress(key: "Escape"))
            case "blank": .click(.point(WindowPoint(x: 400, y: 500)))
            default: .click(.element(try await live.element(target).ref))
            }
            let result = try await live.perform(intent)
            #expect(result.isUncertain && result.text.contains("expect"), "\(result.text)")
            #expect(try await live.page("clock.textContent") == "1")
        }
    }

    @Test func aChangeDoesNotReplaceTheExpectedOne() async throws {
        try await Self.on("<button class=at onclick=\"out.textContent='failed'\">Save</button>") { live in
            let save = try await live.element("Save")
            let result = try await live.perform(.click(.element(save.ref), expect: Condition(.textPresent, text: "saved")))
            #expect(result.isUnverified, "\(result.text)")
        }
    }

    // MARK: What the reader sees

    @Test(arguments: ["harmless", "parentNode", "getAttribute", "elements"])
    func fieldNamesDoNotHideHandlers(name: String) async throws {
        try await Self.on("""
            <div id=wrap><form id=f onsubmit="return false"><button type=button class=at>Quiet</button></form></div>
            <div><input name=\(name) form=f style="position:absolute;top:300px"></div><script>wrap.addEventListener('click',()=>{})</script>
            """) { live in
            let quiet = try await live.element("Quiet")
            let signals = try #require(await live.driver.signals(for: .element(quiet.ref), in: live.window))
            #expect(signals.clickHandlers == .onAncestor && signals.form != nil)
        }
    }

    // MARK: Passwords

    @Test func aFormerPasswordInAShadowRootStaysSecret() async throws {
        try await Self.on("""
            <div id=early></div><div id=late>later</div><script>early.attachShadow({mode:'open'}).innerHTML='<p>login</p>';
            window.add=(root,label)=>{const i=document.createElement('input');i.type='password';i.setAttribute('aria-label',label);root.append(i);
            i.value='hunter-'+label;i.type='text';return 1}</script>
            """) { live in
            _ = try await live.element("login")
            _ = try await live.page("add(early.shadowRoot,'one')")
            _ = try await live.page("(late.attachShadow({mode:'open'}),document.body.append(document.createElement('i')),1)")
            _ = try await live.element("ready")
            _ = try await live.page("add(late.shadowRoot,'two')")
            for label in ["one", "two"] {
                let field = try await live.element(label)
                #expect(field.isSecure && field.value == nil, "\(label)")
                let wait = Task { try await live.driver.waitFor(Condition(.textPresent, text: "hunter-\(label)")!, in: live.window) }
                let other = try await live.driver.waitFor(Condition(.textPresent, text: label)!, in: live.window)
                #expect(!other.summary.contains("hunter"))
                wait.cancel()
                #expect((try? await wait.value) == nil)
            }
        }
    }

    @Test func aFormerPasswordStaysSecretForTheNextConnection() async throws {
        try await Self.on("<input id=p class=at type=password aria-label=Key value=hunter2>") { live in
            #expect(try await live.element("Key").isSecure)
            _ = try await live.page("(p.type='text',1)")
            live.driver.forget(live.window)
            let field = try await live.element("Key")
            #expect(field.isSecure && field.value == nil)
        }
    }
}
