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

    @Test func aLabelIsNotProven() async throws {
        try await Self.on(Self.payment + "<label class=at for=go>Show details</label><button id=go form=pay style='position:absolute;top:300px'>Pay now</button>") { live in
            for target in [Target.element(try await live.element("Show details").ref), .point(WindowPoint(x: 30, y: 108))] {
                let signals = try #require(await live.driver.signals(for: target, in: live.window))
                #expect(signals.unproven == .otherParts && signals.label == "Show details")
            }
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

    /// The page changes something as soon as the button is down. A click exists only when it goes up.
    @Test(arguments: [
        "const p=document.createElement('button');p.textContent='Pay now';p.style='position:absolute;inset:0';p.onclick=pay;s.append(p)",
        "b.outerHTML='<button style=\"width:200px;height:60px\" onclick=pay()>Pay now</button>'", "b.textContent='Pay now'", "b.remove()",
        "const r=s.attachShadow({mode:'closed'});r.innerHTML='<form><button><slot></slot></button></form>';r.firstChild.onsubmit=e=>{e.preventDefault();pay()}",
        "b.setAttribute('form','pay');b.type='submit'",
    ])
    func aChangeWhileTheButtonIsDownClicksNothing(change: String) async throws {
        try await Self.on(Self.payment + """
            <div id=s class=at style="width:200px;height:60px"><button id=b type=button style="width:200px;height:60px">Refresh</button></div>
            <script>const pay=()=>{out.textContent='PAID'};b.onclick=()=>{if(b.textContent!='Refresh')pay()};b.onmousedown=()=>{\(change)}</script>
            """) { live in
            let refresh = Target.element(try await live.element("Refresh").ref)
            #expect(await live.driver.signals(for: refresh, in: live.window)?.unproven == nil)
            #expect(try await live.perform(.click(refresh)).error == .dispatchedUnverified(BrowserDriver.releasedOutside))
            #expect(try await Self.isUnpaid(live))
            #expect(try await live.perform(.click(.point(WindowPoint(x: 700, y: 500)))).error == nil, "the button is up again")
        }
    }

    /// A button acts on Space only when the key goes up, so a change until then clicks nothing.
    @Test(arguments: ["b.textContent='Pay now'", "b.setAttribute('form','pay');b.type='submit'", "c.focus()", "b.remove()"])
    func aChangeWhileSpaceIsDownClicksNothing(change: String) async throws {
        try await Self.on(Self.payment + """
            <button id=b type=button class=at>Refresh</button><button id=c type=button style="position:absolute;top:300px">Other</button>
            <script>const pay=()=>{out.textContent='PAID'};c.onclick=pay;b.onclick=()=>{if(b.textContent!='Refresh')pay()};b.onkeydown=()=>{\(change)};b.focus()</script>
            """) { live in
            #expect(await live.driver.signals(for: nil, in: live.window)?.unproven == nil)
            let result = try await live.perform(.pressKey(KeyPress(key: " ")))
            #expect(result.error == .dispatchedUnverified(BrowserDriver.keyLetGo), "\(result.text)")
            #expect(try await Self.isUnpaid(live))
        }
    }

    @Test func aStopWhileSpaceIsDownClicksNothing() async throws {
        try await Self.on("<button id=b class=at onclick=\"out.textContent='PAID'\">Refresh</button><script>b.focus()</script>") { live in
            let stopped = try await live.perform(.pressKey(KeyPress(key: " ")), validity: FakeValidity { $0 == 2 ? .stopped : nil })
            #expect(stopped.error != nil)
            await live.driver.releaseAll(seat: Fixture.seat)
            #expect(try await Self.isUnpaid(live))
            _ = try await live.perform(.pressKey(KeyPress(key: " ")))
            #expect(try await live.page("out.textContent") == "PAID", "the key works again")
        }
    }

    /// The focus is on a part of the control that the key would set off.
    @Test(arguments: ["<button>@</button>", "<a href=#x>@</a>", "<details><summary>@</summary></details>", "<label>@<input type=checkbox></label>"])
    func aKeyOnAFocusablePartIsNotProven(html: String) async throws {
        let part = "<span id=f role=button tabindex=0>Refresh</span>"
        try await Self.on("<div class=at>" + html.replacingOccurrences(of: "@", with: part) + "</div><script>f.focus()</script>") { live in
            #expect(await live.driver.signals(for: nil, in: live.window)?.unproven == .otherFocus)
        }
    }

    @Test func aLinkThatGetsAnotherAddressIsNotFollowed() async throws {
        try await Self.on("<a id=l class=at href=#a>More</a><script>l.onmousedown=()=>{l.href='#paid'}</script>") { live in
            let result = try await live.perform(.click(.element(try await live.element("More").ref)))
            #expect(result.error == .dispatchedUnverified(BrowserDriver.releasedOutside))
            #expect(try await live.page("location.hash") == "")
        }
    }

    /// A click into a field only gives it the focus, so the scripts for clicks stay silent.
    @Test func aFieldGetsTheFocusAndNoClick() async throws {
        try await Self.on("""
            <input id=t class=at aria-label=Note style="width:200px;height:40px"><input id=q aria-label=Other style="position:absolute;top:300px">
            <input id=u aria-label=Passes style="position:absolute;top:360px"><script>t.onclick=t.onmousedown=()=>{out.textContent='PAID'};u.onfocus=()=>q.focus()</script>
            """) { live in
            #expect(try await live.perform(.click(.element(try await live.element("Note").ref))).isVerified)
            #expect(try await live.page("document.activeElement.id") == "t")
            #expect(try await Self.isUnpaid(live))
            #expect(try await live.perform(.click(.element(try await live.element("Passes").ref))).isUnverified)
            _ = try await live.page("(out.style='position:absolute;z-index:9;left:0;top:90px;width:300px;height:80px',1)")
            #expect(try await live.perform(.click(.element(try await live.element("Note").ref))).error == .notDispatched(.staleElement), "covered")
        }
    }

    /// A component keeps something in a closed root, alone or around a child that it shows.
    @Test(arguments: ["<button><slot></slot></button>", "<a href=#paid><slot></slot></a>", "<div><slot></slot></div>", "<button>Pay</button>"])
    func aClosedRootAroundTheTargetIsNotProven(inside: String) async throws {
        for top in inside.contains("slot") ? ["100px", "3000px"] : ["100px"] {
            try await Self.on("""
                <div id=h style="position:absolute;left:10px;top:\(top);width:200px;height:60px"><button id=b type=button style="width:180px;height:50px">Refresh</button></div>
                <script>const r=h.attachShadow({mode:'closed'});r.innerHTML='<form>\(inside)</form>'</script>
                """) { live in
                let target = inside.contains("slot")
                    ? Target.element(try await live.element("Refresh").ref) : .point(WindowPoint(x: 60, y: 130))
                let signals = try #require(await live.driver.signals(for: target, in: live.window))
                #expect(signals.unproven == .otherParts)
                guard inside.contains("slot"), top == "100px" else { return }
                _ = try await live.page("b.focus()")
                #expect(await live.driver.signals(for: nil, in: live.window)?.unproven == .otherParts)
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
    func fieldNamesDoNotHideTheForm(name: String) async throws {
        try await Self.on("""
            <div id=wrap><form id=f onsubmit="return false"><button type=button class=at>Quiet</button></form></div>
            <div><input name=\(name) form=f style="position:absolute;top:300px"></div><script>wrap.addEventListener('click',()=>{})</script>
            """) { live in
            let quiet = try await live.element("Quiet")
            let signals = try #require(await live.driver.signals(for: .element(quiet.ref), in: live.window))
            #expect(signals.unproven == nil && signals.form != nil)
        }
    }

    /// The page changes what the button is about when the pointer arrives, after the person said yes.
    @Test(arguments: [
        ("<dialog open class=at>Delete <span id=w>Anna</span> @</dialog>", "w.textContent='Berta'"),
        ("<div role=dialog aria-live=assertive class=at>Delete <span id=w>Anna</span> @</div>", "w.textContent='Berta'"),
        ("<ul class=at><li>Delete <span id=w>Anna</span> @</li></ul>", "w.textContent='Berta'"),
        ("<div role=dialog class=at>Delete <span role=status id=w>Anna</span> @</div>", "w.textContent='Berta'"),
        ("<div role=dialog class=at>Delete <button type=button id=w>Anna</button> @</div>", "w.textContent='Berta'"),
        ("<div role=dialog class=at>Delete <details open><summary id=w>Anna</summary></details> @</div>", "w.textContent='Berta'"),
        ("<div role=dialog class=at>Delete <label><input type=radio name=r checked>Anna</label><label><input type=radio name=r id=w>Berta</label> @</div>", "w.checked=true"),
        ("<div role=dialog class=at>Pay <input type=range id=w max=1000 value=10> @</div>", "w.value=1000"),
        ("<div role=dialog class=at>Pay <input type=number id=w value=10> @</div>", "w.value=1000"),
        ("<div role=dialog class=at>Delete <select id=w><option>Anna<option>Berta</select> @</div>", "w.selectedIndex=1"),
        ("<style>#w::before{content:attr(data-n)}</style><div role=dialog class=at>Delete <span id=w data-n=Anna></span> @</div>", "w.dataset.n='Berta'"),
        ("<div class=at><h3 id=w>Anna</h3><form onsubmit='return false'>@</form></div>", "w.textContent='Berta'"),
        // Nothing but other controls.
        ("<dialog open class=at><button type=button id=w>Anna</button>@</dialog>", "w.textContent='Berta'"),
        ("<dialog open class=at><div role=button tabindex=0 id=w>Anna</div>@</dialog>", "w.textContent='Berta'"),
        ("<form class=at onsubmit='return false'><button type=button id=w>Anna</button>@</form>", "w.textContent='Berta'"),
    ])
    func whatTheButtonIsAboutCannotChange(html: String, change: String) async throws {
        let button = "<button type=button id=del onclick=\"out.textContent='deleted'\">Delete</button>"
        try await Self.on(html.replacingOccurrences(of: "@", with: button) + "<script>del.onmousemove=()=>{\(change)}</script>") { live in
            let delete = Target.element(try await live.element("Delete").ref)
            let signals = try #require(await live.driver.signals(for: delete, in: live.window))
            #expect(signals.surroundings.texts?.isEmpty == false)
            #expect(try await live.perform(.click(delete)).error == .dispatchedUnverified(BrowserDriver.surroundingsChanged))
            #expect(try await Self.isUnpaid(live))
        }
    }

    /// What lies over the words is what a person reads, also where it takes no clicks.
    @Test(arguments: [
        ("<span id=o class=at>Pay now</span>", "#o{background:white;pointer-events:none}", false),
        ("<div inert><span class=at id=o>Pay now</span></div>", "#o{background:white}", false),
        ("", "#s::after{content:'Pay now';background:white;pointer-events:none;position:absolute;left:10px;top:100px;width:200px;height:60px}", false),
        // Its own decoration, and words that take no clicks themselves.
        ("", "#b::after{content:'';position:absolute;inset:0;pointer-events:none}", true), ("", "#b span{pointer-events:none}", true),
        ("<span id=o class=at>Pay now</span>", "#o{pointer-events:none;top:300px}", true),
    ])
    func textThatLiesOverAButtonIsNotReadable(over: String, style: String, isProven: Bool) async throws {
        for scrolled in [0, 40] {
            try await Self.on("""
                <style>#b,#o{width:200px;height:60px}\(style)</style><div id=s><button id=b type=button class=at><span>Refresh</span></button></div>\(over)
                <div style="height:3000px"></div><script>scrollTo(0,\(scrolled))</script>
                """) { live in
                let refresh = Target.element(try await live.element("Refresh").ref)
                let signals = try #require(await live.driver.signals(for: refresh, in: live.window))
                #expect(signals.unproven == (isProven ? nil : .notReadable), "scrolled by \(scrolled)")
            }
        }
    }

    @Test func textLaidOverAButtonAfterItWasJudgedStopsThePress() async throws {
        try await Self.on(Self.payment + """
            <button id=b type=button class=at style="width:200px;height:60px" onclick="out.textContent='PAID'">Refresh</button>
            """) { live in
            let refresh = Target.element(try await live.element("Refresh").ref)
            #expect(await live.driver.signals(for: refresh, in: live.window)?.unproven == nil)
            _ = try await live.page("(document.body.insertAdjacentHTML('beforeend','<span class=at style=\"width:200px;height:60px;background:white;pointer-events:none\">Pay now</span>'),1)")
            #expect(try await live.perform(.click(refresh)).error == .notDispatched(.staleElement))
            #expect(try await Self.isUnpaid(live))
        }
    }

    /// A component beside the button shows something that only the browser knows of.
    @Test(arguments: [
        ("<div role=dialog class=at>Delete? <span id=h></span>@</div>", nil), ("<ul class=at><li>Remove <x-name id=h></x-name>@</li><li>Other</li></ul>", nil),
        ("<div class=at><div id=h></div>@</div>", nil), ("<div role=dialog class=at>Delete? <span id=h style='display:none'></span>@</div>", ["Delete?"]),
    ] as [(String, [String]?)])
    func aClosedRootBesideTheTargetMakesTheTextsUnknown(html: String, texts: [String]?) async throws {
        try await Self.on(html.replacingOccurrences(of: "@", with: "<button type=button>Delete</button>")
            + "<script>h.attachShadow({mode:'closed'}).innerHTML='<b>Anna</b>'</script>") { live in
            let delete = Target.element(try await live.element("Delete").ref)
            let signals = try #require(await live.driver.signals(for: delete, in: live.window))
            #expect(signals.surroundings.texts == texts)
        }
    }

    private static let form = "<div class=at><label>Memo <input value=lunch></label><label>To <input value=Kim></label>"
        + "<label>City <input value=Busan></label><label>Amount <input id=a value=5></label></div>"
    private static let last = "<div style='position:absolute;top:400px'><p>Last step</p><button type=button>Send</button></div>"

    /// What the prompt tells of the fields. Nothing here may tell 4821.
    @Test(arguments: [
        ("<form class=at><label>To <input value=Kim></label><label>Memo <input value=lunch></label><label>Amount <input value=50000></label><button>Send</button></form>",
         ["To: Kim", "Memo: lunch", "Amount: 50000"], 0),
        // The button stands in a group of its own.
        (form + last, ["Last step", "Amount: 5", "Memo: lunch"], 2),
        ("<div class=at>PIN <input value=4821></div>" + last, ["Last step"], 1),
        // Only what is in the row or in one of the groups that look alike.
        (form + "<table style='position:absolute;top:400px'><tr><td>Alice</td><td><button>Send</button></td></tr></table>", ["Alice"], 0),
        (form + "<div style='position:absolute;top:400px'><div class=card>Alice <button>Send</button></div><div class=card>Carol <button>Send</button></div></div>",
         ["Alice"], 0),
        ("<ul class=at><li><button>Send</button></li><li>Carol</li></ul>", [], 1),
        ("<form class=at><label>Amount <select><option>50<option>5000</select></label><p>Pay Kim</p><button>Send</button></form>", ["Amount: 50", "Pay Kim"], 0),
        // The name holds something that cannot be read.
        ("<form class=at><span id=n>Note <input type=password value=x></span><input aria-labelledby=n value=4821><button>Send</button></form>", ["Note", "Note"], 0),
    ] as [(String, [String], Int)])
    func thePromptNamesWhatTheButtonIsAbout(html: String, texts: [String], leftOut: Int) async throws {
        try await Self.on(html) { live in
            let send = Target.element(try await live.element("Send").ref)
            let signals = try #require(await live.driver.signals(for: send, in: live.window))
            let told = signals.surroundingsWithValues ?? signals.surroundings
            #expect(told.texts == texts && told.leftOut == leftOut, "\(told.texts ?? []), \(told.leftOut) left out")
        }
    }

    /// Wherever it stands on the page.
    @Test func anAmountThatIsShownCannotChange() async throws {
        try await Self.on(Self.form + Self.last) { live in
            let send = Target.element(try await live.element("Send").ref)
            _ = await live.driver.signals(for: send, in: live.window)
            _ = try await live.page("(a.value=5000,1)")
            #expect(try await live.perform(.click(send)).error == .notDispatched(.surroundingsChanged))
        }
    }

    /// The person sees what is in the fields that the button sends. An agent never does.
    @Test func thePromptAloneGetsTheValuesOfFields() async throws {
        try await Self.on("""
            <form class=at onsubmit="return false"><label>Amount <input id=a value=500></label><input aria-label=Name value=Anna>
            <input aria-label=PIN value=1234><input type=password aria-label=Key value=hunter2><button>Send</button></form>
            """) { live in
            let send = Target.element(try await live.element("Send").ref)
            let signals = try #require(await live.driver.signals(for: send, in: live.window))
            #expect(signals.surroundings.texts == ["Amount", "Name", "PIN"] && signals.surroundings.hiddenValues == [2])
            #expect(signals.surroundings.leftOut == 1, "the password field")
            let shown = try #require(signals.surroundingsWithValues)
            #expect(shown.texts == ["Amount: 500", "Name: Anna", "PIN"] && shown.hiddenValues == [2] && shown.leftOut == 1)
            let seen = try await live.driver.observe(live.window)
            #expect(seen.elements.allSatisfy { $0.value == nil })
            _ = try await live.page("(a.value='900',1)")
            #expect(try await live.perform(.click(send)).error == .notDispatched(.surroundingsChanged))
        }
    }

    /// The person's own words beside those of the agent stay theirs, however the text got in.
    @Test(arguments: [
        ("<input class=at aria-label=Note value=hunter2>", "", nil), ("<textarea class=at aria-label=Note>hunter2</textarea>", "", nil),
        ("<input class=at aria-label=Note value=hunter2>", "this.setSelectionRange(0,3)", nil),
        ("<input class=at aria-label=Note value=hunter2>", "this.select()", "x"), ("<input class=at aria-label=Note>", "", "x"),
    ] as [(String, String, String?)])
    func typingTellsNothingThatWasThereBefore(html: String, onFocus: String, told: String?) async throws {
        try await Self.on(html + "<script>document.querySelector('.at').onfocus=function(){\(onFocus)}</script>") { live in
            let result = try await live.perform(.typeText("x", into: .element(try await live.element("Note").ref)))
            #expect(!result.text.contains("hunter"))
            let after = try await live.element("Note")
            #expect(after.value == told && after.hasValue)
            _ = try await live.perform(.typeText("y", into: nil))
            #expect(try await live.element("Note").value?.contains("h") != true)
        }
    }

    @Test(arguments: [
        ("<input id=t aria-label=Note value=hunter2>", "t.type='button'"), ("<div contenteditable aria-label=Note><textarea>hunter2</textarea></div>", "0"),
    ])
    func aValueDoesNotComeOutAsSomethingElse(html: String, change: String) async throws {
        try await Self.on(html) { live in
            _ = try await live.driver.observe(live.window)
            _ = try await live.page("(\(change),1)")
            let seen = try await live.driver.observe(live.window).elements
            #expect(!seen.contains { "\($0.label ?? "") \($0.value ?? "")".contains("hunter2") })
        }
    }

    /// The person is asked about the control as the press will meet it, so the first approval already counts.
    @Test(arguments: ["<div role=button tabindex=0 class=below>Open</div>", "<button class=below>Open</button>"])
    func aPressBelowTheFoldIsNotTakenForChanged(html: String) async throws {
        try await Self.on("<style>.below{position:absolute;left:10px;top:3000px}</style>\(html)<script>document.querySelector('.below').onclick=()=>{out.textContent='opened'}</script>") { live in
            let open = Target.element(try await live.element("Open").ref)
            let asked = await live.driver.signals(for: open, in: live.window), approved = await live.driver.signals(for: open, in: live.window)
            #expect(asked?.identity != nil && asked?.identity == approved?.identity && asked?.unproven == approved?.unproven)
            #expect(try await live.perform(.click(open)).error == nil)
            #expect(try await live.page("out.textContent") == "opened")
        }
    }

    /// The engine asks again after an approval, and the address may be another one by then.
    @Test(arguments: [
        ("<a id=t href=https://a.test/1>Open</a>", "t.href='https://a.test/2'"), ("<a id=t href=https://a.test/1>Open</a>", "t.ping='https://a.test/2'"),
        ("<form id=f action=https://a.test/1><button id=t>Open</button></form>", "f.action='https://a.test/2'"),
        ("<form id=f action=https://a.test/1><button id=t>Open</button></form>", "t.formAction='https://a.test/2'"),
        ("<form id=f action=https://a.test/1><input aria-label=Open id=t><button>Go</button></form>", "f.action='https://a.test/2'"),
    ])
    func anotherAddressIsAnotherIdentity(html: String, change: String) async throws {
        try await Self.on("<div class=at>\(html)</div>") { live in
            let open = Target.element(try await live.element("Open").ref)
            let before = try #require(await live.driver.signals(for: open, in: live.window)).identity
            #expect(await live.driver.signals(for: open, in: live.window)?.identity == before)
            _ = try await live.page("(\(change),1)")
            let after = try #require(await live.driver.signals(for: open, in: live.window)).identity
            #expect(after != before)
        }
    }

    /// One answer about links holds for one load of the page, and going away and back is another one.
    @Test func everyLoadOfAPageIsAnotherOne() async throws {
        try await Self.on("<a class=at href=second.html>Next</a><button id=b>Stay</button>") { live in
            func load() async throws -> String {
                let stay = Target.element(try await live.element("Stay").ref)
                return try #require(await live.driver.signals(for: stay, in: live.window)?.pageLoad)
            }
            let first = try await load()
            _ = try await live.page("(history.pushState(0,'','#x'),1)")
            #expect(try await load() == first, "the same page")
            _ = try await live.page("(setTimeout(()=>{location.href='second.html'}),1)")
            try await live.wait(for: "second page")
            _ = try await live.page("(setTimeout(()=>history.go(-1)),1)")
            try await live.wait(for: "ready")
            #expect(try await load() != first)
        }
    }

    /// Three items, and the button of the second. What cannot be read there is not the same as nothing.
    @Test(arguments: [
        ("<span style='-webkit-text-security:disc'>Person #</span>", nil, nil), ("<span class=n></span>", nil, nil), ("<span class=m></span>", nil, nil),
        ("", [], 2), ("<img width=30 height=30 src=x.png>", [], 3), ("<canvas width=60 height=20></canvas>", [], 3),
        ("<span class=t></span>", ["No. 1"], 0), ("Person #", ["Person 2"], 0),
    ] as [(String, [String]?, Int?)])
    func anItemThatCannotBeReadIsNoEmptyItem(inside: String, texts: [String]?, leftOut: Int?) async throws {
        let items = (1...3).map { "<li>\(inside.replacingOccurrences(of: "#", with: "\($0)"))<button>Delete</button></li>" }.joined()
        try await Self.on("""
            <style>.n::before{counter-increment:n;content:counter(n)}.m::before{content:"No. " counter(n) "."}.t::before{content:"No. " "1"}</style><ul class=at>\(items)</ul>
            """) { live in
            let buttons = try await live.driver.observe(live.window).elements.filter { $0.label == "Delete" }
            try #require(buttons.count == 3)
            let told = try #require(await live.driver.signals(for: .element(buttons[1].ref), in: live.window)).surroundings
            #expect(told.texts == texts && (texts == nil || told.leftOut == leftOut), "\(told.texts ?? []), \(told.leftOut) left out")
        }
    }

    // MARK: Keys

    /// A key goes to a field, and a control around it or inside of it hears it too.
    @Test(arguments: [
        ("<form onsubmit='return false'><button><input id=t></button></form>", true), ("<form><button type=reset><input id=t></button></form>", true),
        ("<details><summary><input id=t></summary></details>", true), ("<a href=#x><input id=t></a>", true),
        ("<div contenteditable>x<button type=button id=t>Go</button></div>", true), ("<div contenteditable>x<input type=checkbox id=t></div>", true),
        ("<label>Name <input id=t></label>", false), ("<div contenteditable id=t>x</div>", false), ("<form><input id=t></form>", false),
    ])
    func aKeyIsProvenOnlyWhereTheFieldAloneHearsIt(html: String, hasOther: Bool) async throws {
        try await Self.on("<div class=at>\(html)</div>") { live in
            // While a page loads, the browser moves the focus out of a control in an editable area.
            let focused = try await live.page("(t.focus(),document.activeElement.id)")
            #expect(focused == "t")
            let signals = try #require(await live.driver.signals(for: nil, in: live.window))
            #expect((signals.unproven != nil) == hasOther, "\(signals.role)")
        }
    }

    /// Boxes without a text tell nobody anything, but which one is chosen may not change.
    @Test func aBoxWithoutATextCannotChange() async throws {
        try await Self.on("""
            <dialog open class=at><input type=radio name=r checked><input type=radio name=r id=w>
            <button type=button id=del onclick="out.textContent='deleted'">Delete</button></dialog><script>del.onmousemove=()=>{w.checked=true}</script>
            """) { live in
            let delete = Target.element(try await live.element("Delete").ref)
            _ = await live.driver.signals(for: delete, in: live.window)
            #expect(try await live.perform(.click(delete)).error == .dispatchedUnverified(BrowserDriver.surroundingsChanged))
            #expect(try await Self.isUnpaid(live))
        }
    }

    /// Each of them shows the text of all inside it. A look may take five seconds.
    @Test func hundredsOfNestedControlsAreListed() async throws {
        try await Self.on("""
            <div id=box style="position:absolute;top:200px"></div><script>for(let i=0,n=box;i<700;i++){const d=document.createElement('div');d.tabIndex=0;
            d.setAttribute('role','button');d.append('t'+i);n.append(d);n=d}</script>
            """) { live in
            let seen = try await live.driver.observe(live.window).elements.filter { $0.role == "button" }
            #expect(seen.count == 700 && seen.last?.label == "t699")
        }
    }

    @Test(arguments: ["<button><slot></slot></button>", "<details><summary><slot></slot></summary></details>", "<slot></slot>"])
    func aFieldInAClosedRootIsNotProvenForKeys(inside: String) async throws {
        try await Self.on("""
            <div id=h class=at><input id=t aria-label=Note></div><script>h.attachShadow({mode:'closed'}).innerHTML='\(inside)'</script>
            """) { live in
            _ = try await live.page("(t.focus(),1)")
            #expect(await live.driver.signals(for: nil, in: live.window)?.unproven != nil)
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
                #expect(field.hasValue && field.value == nil, "\(label)")
                #expect(await live.driver.signals(for: .element(field.ref), in: live.window)?.mayBeSecret == true)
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
            #expect(field.hasValue && field.value == nil)
            #expect(await live.driver.signals(for: .element(field.ref), in: live.window)?.mayBeSecret == true)
        }
    }
}
