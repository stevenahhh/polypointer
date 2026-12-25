import Foundation
import Testing
import WebKit
@testable import CDPDriver

/// The page reader in a page of WebKit that is never shown. As in the browser, it runs in a world
/// of its own beside the page. WebKit offers no trusted input here, so everything that needs a real
/// event is covered by `HeadlessTests` only.
@MainActor
private final class ScriptPage: NSObject, WKNavigationDelegate {
    private let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    /// Kept for good: WebKit shares a world by its name, and one that is freed on another thread can be handed out
    /// again before it is gone.
    private static let world = WKContentWorld.world(name: "reader")
    private let loaded = Signal()

    init(_ html: String, at address: URL? = nil) async throws {
        super.init()
        view.navigationDelegate = self
        view.loadHTMLString("<!doctype html><meta charset=utf-8><body style='margin:0'>" + html, baseURL: address)
        try await within { [loaded] in await loaded.wait() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded.fire() }

    /// Runs `body` with the reader as `r` and returns its result.
    @discardableResult
    func read(_ body: String) async throws -> JSONValue {
        let script = "const r = globalThis.reader ??= (\(PageScript.source))('n'); return JSON.stringify(await (async () => { \(body) })()) ?? 'null'"
        let result = try await run(script, in: Self.world)
        return try #require(result.flatMap { JSONValue(parsing: Data($0.utf8)) })
    }

    /// Runs `body` in the world of the page.
    func page(_ body: String) async throws {
        _ = try await run(body + "; return null", in: .page)
    }

    /// A script that runs in circles fails its test instead of holding up all of them.
    private func run(_ script: String, in world: WKContentWorld) async throws -> String? {
        try await within { @MainActor [view] in
            try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: world) as? String
        }
    }

    func observe() async throws -> [JSONValue] { try await read("return r.observe()")["elements"]?.array ?? [] }

    func token(_ label: String) async throws -> String {
        try #require(try await observe().first { $0["label"]?.string == label }?["token"]?.string, "\(label)")
    }

    func judge(_ text: String, present: Bool = true, within token: String? = nil) async throws -> String? {
        let within = token.map { "'\($0)'" } ?? "null"
        return try await read("return r.judge({present: \(present), text: '\(text)', within: \(within)})").string
    }
}

/// One page after the other: the limit of a page must not run while others have their turn.
@Suite(.serialized) @MainActor
struct PageScriptTests {
    @Test func elementsAndTextAreDescribed() async throws {
        let page = try await ScriptPage("""
            <p>Plain <b>text</b></p><button aria-label="Close">x</button><label>Name <input value="Kim"></label>
            <a href="#">Link</a><select aria-label="Size"><option>S<option selected>M</select>
            <input type=checkbox checked aria-label=Agree><p style="display:none">hidden</p><p style="visibility:hidden">unseen</p>
            <div id=host></div><script>host.attachShadow({mode:'open'}).innerHTML='<button>Shadow</button>'</script>
            """)
        let seen = try await page.observe().map { [$0["role"]?.string, $0["label"]?.string, $0["value"]?.string] }
        let expected: [[String?]] = [
            ["text", "Plain text", nil], ["button", "Close", nil], ["textfield", "Name", nil], ["link", "Link", nil],
            ["combobox", "Size", "M"], ["checkbox", "Agree", "1"], ["button", "Shadow", nil],
        ]
        for item in expected { #expect(seen.contains(item), "\(item)") }
        #expect(!seen.contains { $0[1] == "hidden" || $0[1] == "unseen" })
    }

    @Test func aHostilePageCannotChangeTheReader() async throws {
        let page = try await ScriptPage("<button>Real</button>")
        try await page.page("""
            Object.prototype.toJSON = () => 'fake'; Array.prototype.map = () => []; JSON.stringify = () => 'fake';
            Element.prototype.getAttribute = () => 'fake'; Document.prototype.elementFromPoint = () => null
            """)
        #expect(try await page.observe().compactMap { $0["label"]?.string } == ["Real"])
    }

    /// A form answers with its fields before its own properties, and a document with its named elements.
    @Test func namesInThePageHideNothing() async throws {
        let names = [
            "parentNode", "parentElement", "childNodes", "getAttribute", "hasAttribute", "shadowRoot", "assignedSlot", "ownerDocument",
            "localName", "nodeType", "elements", "method", "action", "isContentEditable", "tabIndex", "closest", "getRootNode",
            "getClientRects", "getBoundingClientRect", "isConnected", "querySelectorAll", "title", "form", "labels", "contains",
        ]
        let documentNames = ["body", "documentElement", "activeElement", "elementFromPoint", "createRange", "title", "defaultView", "scrollingElement"]
        func html(_ fields: String, _ images: String) -> String {
            "<div onclick=1><form method=post aria-label=Pay role=group>\(fields)<button>Go</button></form></div>\(images)"
        }
        let hostile = try await ScriptPage(html(
            names.map { "<input type=hidden name=\($0)>" }.joined(), documentNames.map { "<img name=\($0) hidden><form name=\($0)></form>" }.joined()))
        let plain = try await ScriptPage(html("", ""))
        for label in ["Pay", "Go"] {
            var seen: [JSONValue] = []
            for page in [hostile, plain] {
                let token = try await page.token(label)
                seen.append(try await page.read("const s = r.signals('\(token)'); delete s.token; return [s, r.aim({token: '\(token)'}, 'press').x]"))
            }
            #expect(seen[0] == seen[1], "\(label)")
        }
    }

    @Test(arguments: [
        "<input type=password aria-label=Secret value=hunter2>",
        "<input aria-label=Secret value=hunter2 autocomplete='section-a current-password'>",
        "<input aria-label=Secret value=hunter2 style='-webkit-text-security:disc'>",
        "<div contenteditable aria-label=Secret style='-webkit-text-security:disc'>hunter2</div>",
    ])
    func secretsAreInNothingThatIsRead(field: String) async throws {
        let page = try await ScriptPage("<form>\(field)<button aria-describedby=x>Go</button></form>")
        let all = try await page.read("""
            const all = [r.observe()];
            for (const e of all[0].elements) all.push(r.signals(e.token), r.aim({token: e.token}, 'drop'));
            all.push(r.prepareText(null, 'x'));
            return all
            """)
        let text = String(decoding: try #require(all.encoded), as: UTF8.self)
        #expect(text.contains("Secret") && !text.contains("hunter"))
        // The outcome for the right guess is the outcome for a wrong one.
        let secret = try await page.token("Secret")
        for guess in ["hunter2", "h", "wrong"] {
            #expect(try await page.judge(guess) == "fails")
            #expect(try await page.judge(guess, present: false) == "holds")
            #expect(try await page.judge(guess, within: secret) == "secure")
            #expect(try await page.judge(guess, present: false, within: secret) == "secure")
        }
        #expect(try await page.judge("Secret", within: secret) == "holds")
        #expect(try await page.judge("Secret") == "holds")
    }

    @Test(arguments: ["text", "button", "submit", "reset"])
    func aPasswordStaysSecretWhateverItsFieldBecomes(type: String) async throws {
        let page = try await ScriptPage("<form><input id=p type=password title=Key value=hunter2><button type=button>Near</button></form>")
        try await page.read("return r.size()")
        try await page.page("p.type = '\(type)'")
        #expect(try await page.observe().first?["value"] == .null)
        let told = try await page.read("return [r.observe(), r.signals('\(try await page.token("Near"))')]")
        #expect(!"\(told)".contains("hunter2"))
        #expect(try await page.judge("hunter2") == "fails")
    }

    @Test func aFormerPasswordIsNoticedWhereverItAppears() async throws {
        let add = "const add = (root, label) => { const i = document.createElement('input'); i.type = 'password'; i.setAttribute('aria-label', label); root.append(i); i.value = 'hunter2'; i.type = 'text' }; "
        let page = try await ScriptPage("""
            <div id=early></div><div id=late></div><iframe id=inner srcdoc="<p>in</p>"></iframe>
            <script>early.attachShadow({mode:'open'}).innerHTML='<div id=deep></div>'</script>
            """)
        try await page.read("return r.size()")
        try await page.page(add + "add(early.shadowRoot, 'one'); add(document.body, 'light'); add(inner.contentDocument.body, 'frame')")
        // A root inside a root, and one that comes with the element that has it.
        try await page.page(add + "const host = document.createElement('div'); host.attachShadow({mode: 'open'}); early.shadowRoot.append(host); window.late2 = host")
        try await page.page(add + "add(late2.shadowRoot, 'two')")
        // One that nothing tells of is found with the first event from inside it.
        try await page.page(add + "late.attachShadow({mode: 'open'}).innerHTML = '<button>b</button>'; late.shadowRoot.firstChild.dispatchEvent(new Event('pointerdown', {bubbles: true, composed: true})); add(late.shadowRoot, 'three')")
        let fields = try await page.observe().filter { $0["role"] == "textfield" }
        #expect(fields.count == 4 && fields.allSatisfy { $0["filled"] == true && $0["value"] == .null })
        #expect(try await page.judge("hunter2") == "fails")
    }

    /// Outside, a field has a value or none. States and editable areas are told, since they are part of the page.
    @Test(arguments: [
        ("<input aria-label=X value=hunter2>", nil, true), ("<input aria-label=X>", nil, false), ("<textarea aria-label=X>hunter2</textarea>", nil, true),
        ("<input type=number aria-label=X value=7>", nil, true), ("<input type=email aria-label=X value=a>", nil, true),
        ("<input type=checkbox aria-label=X checked>", "1", false), ("<input type=range aria-label=X value=7>", "7", false),
        ("<select aria-label=X><option>One<option selected>Two</select>", "Two", false), ("<div contenteditable aria-label=X>draft</div>", "draft", false),
        ("<div contenteditable aria-label=X style='-webkit-text-security:disc'>hunter2</div>", nil, false),
    ] as [(String, String?, Bool)])
    func theValueOfAFieldIsNotTold(html: String, value: String?, isFilled: Bool) async throws {
        let page = try await ScriptPage(html)
        let seen = try #require(try await page.observe().first { $0["label"] == "X" })
        #expect(seen["value"] == value.map { .string($0) } ?? .null && seen["filled"] == .bool(isFilled))
        #expect(try await page.judge("hunter2") == "fails")
        let token = try await page.token("X")
        let told = try await page.read("return [r.observe(), r.signals('\(token)')]")
        #expect(!"\(told)".contains("hunter2"))
    }

    @Test func whatTheAgentTypedIsToldUntilItChanges() async throws {
        let page = try await ScriptPage("<input id=t aria-label=X>")
        try await page.page("t.focus()")
        #expect(try await page.read("return r.prepareText(null, 'hello')") == [:])
        try await page.page("t.value = 'hello'")
        #expect(try await page.observe().first?["value"] == .null, "not before it was checked")
        #expect(try await page.read("return r.textArrived()") == true)
        #expect(try await page.observe().first?["value"] == "hello")
        #expect(try await page.judge("hello") == "holds")
        try await page.page("t.value = 'hello!'")
        #expect(try await page.observe().first?["value"] == .null)
        #expect(try await page.judge("hello") == "fails")
    }

    @Test(arguments: [
        "<label>비밀번호 <input id=t></label>", "<label for=t>PIN</label><input id=t>", "<span id=s>인증번호</span><input id=t aria-labelledby=s>",
        "<input id=t title=OTP>", "<div>Password <input id=t></div>", "<input id=t placeholder='PIN (4 digits)'>", "<input id=t placeholder='Security code'>",
        "<input id=t placeholder='인증 코드'>", "<input id=t name=userPin>", "<input id=t name=smsCode>", "<input id=t name=j_password>", "<input id=t name=pw2>",
        "<input id=t placeholder='Your pass:'>", "<input id=t placeholder=Пароль>", "<input id=t placeholder=ＰＩＮ>", "<input id=t autocomplete=one-time-code>",
        "<textarea id=t aria-label=암호></textarea>", "<input id=t type=password>", "<div id=t contenteditable aria-label=비번></div>",
    ])
    func wordsOfASecretMakeTypingAsk(html: String) async throws {
        let page = try await ScriptPage(html)
        try await page.read("return r.size()")
        try await page.page("t.focus(); if (t.type == 'password') { t.type = 'text' }")
        let seen = try await page.read("return r.signals(r.focused().token, true)")
        #expect(BrowserDriver.mayBeSecret(seen) == true)
    }

    @Test(arguments: [
        "<input id=t placeholder='장비번호'>", "<input id=t placeholder='암호화폐 검색'>", "<input id=t name=shipping>", "<input id=t name=compass>",
        "<input id=t placeholder='Search'>", "<label>Name <input id=t></label>", "<input id=t name=spinner>", "<input id=t placeholder='Passport'>",
    ])
    func ordinaryWordsDoNot(html: String) async throws {
        let page = try await ScriptPage(html)
        try await page.page("t.focus()")
        let seen = try await page.read("return r.signals(r.focused().token, true)")
        #expect(BrowserDriver.mayBeSecret(seen) == false)
    }

    @Test func conditionsFollowTheirRules() async throws {
        let page = try await ScriptPage("""
            <div id=box role=group aria-label=Box><p id=out>처리 완료</p><div contenteditable aria-label=Note>Done now</div></div><p>Outside</p>
            """)
        let box = try await page.token("Box")
        #expect(try await page.judge("완료") == "holds")
        #expect(try await page.judge("완료".decomposedStringWithCanonicalMapping) == "holds")
        #expect(try await page.judge("done") == "fails", "case counts")
        #expect(try await page.judge("Done now", within: box) == "holds")
        #expect(try await page.judge("Outside", within: box) == "fails")
        #expect(try await page.judge("Outside", present: false, within: box) == "holds")
        // The named element may change; only its absence ends the condition.
        try await page.page("out.textContent = 'Failed'")
        #expect(try await page.judge("Failed", within: box) == "holds")
        try await page.page("box.remove()")
        #expect(try await page.judge("Failed", present: false, within: box) == "gone")
    }

    @Test func whatCannotBeReadIsNotCalledAbsent() async throws {
        let page = try await ScriptPage("<p>Here</p><iframe sandbox srcdoc='<p>Inside</p>' style='width:200px;height:100px'></iframe>")
        #expect(try await page.judge("Inside", present: false) == "unknown")
        #expect(try await page.judge("Here") == "holds")
        let large = try await ScriptPage("<div id=big></div><p>End</p>")
        try await large.page("big.innerHTML = '<i>a</i>'.repeat(31000)")
        #expect(try await large.judge("End", present: false) == "unknown")
        #expect(try await large.read("return r.observe().truncated") == true)
    }

    @Test func aReferenceStandsForOneElementWithOneLabel() async throws {
        let page = try await ScriptPage("<button id=a>저장</button><button aria-label=Quiet id=q>Pay</button>")
        let save = try await page.token("저장"), quiet = try await page.token("Quiet")
        #expect(try await page.token("저장") == save)
        let same = try await page.read("return r.signals('\(save)')")
        #expect(same["token"]?.string == save && same["label"] == "저장")
        #expect(try await page.read("return r.signals('\(quiet)')")["text"] == "Pay", "what is shown differs from the name")

        try await page.page("a.textContent = '삭제'; q.textContent = 'Delete'")
        for token in [save, quiet] {
            #expect(try await page.read("return r.signals('\(token)')")["problem"] == "stale")
            #expect(try await page.read("return r.aim({token: '\(token)'}, 'press')")["problem"] == "stale")
        }
        #expect(try await page.token("삭제") != save)
        // A new element that looks the same is another one.
        let deleted = try await page.token("삭제")
        try await page.page("a.outerHTML = a.outerHTML")
        #expect(try await page.read("return r.signals('\(deleted)')")["problem"] == "stale")
    }

    @Test func aRoleThePageClaimsIsNotNative() async throws {
        let page = try await ScriptPage("""
            <input aria-label=a><select aria-label=b></select><div contenteditable aria-label=c>x</div><input role=button aria-label=d>
            <div role=textfield aria-label=e>x</div><button role=combobox aria-label=f>x</button>
            <div tabindex=0 aria-label=g>x</div><p>h</p>
            """)
        for (label, role, origin) in [
            ("a", "textfield", "native"), ("b", "combobox", "native"), ("c", "textfield", "native"), ("d", "textfield", "native"),
            ("e", "textfield", "page"), ("f", "combobox", "page"), ("g", "group", "unknown"), ("h", "text", "unknown"),
        ] {
            let seen = try await page.read("return r.signals('\(try await page.token(label))')")
            #expect(seen["role"]?.string == role && seen["origin"]?.string == origin, "\(label)")
        }
    }

    @Test(arguments: [
        ("<ul><li>Apple <button>T</button></li><li>Pear <button>T</button></li></ul>", "yes", ["Apple"]),
        ("<table><tr><td>12</td><td><b>An</b>na</td><td><button>Edit</button><button>T</button></td></tr></table>", "yes", ["12", "Anna"]),
        ("<main><div><h3>One</h3><p><button>T</button></p></div><div><h3>Two</h3><p><button>T</button></p></div></main>", "yes", ["One"]),
        ("<div class=card>One <button>T</button></div><div class=card>Two <button>T</button></div>", "yes", ["One"]),
        // The nearest text comes first. A role of the page leaves nothing out.
        ("<ul><li><h3>Far</h3><p>Near <span role=timer>9</span><progress></progress><button>T</button></p></li></ul>", "yes", ["Near", "9", "Far"]),
        ("<ul><li><input value=Mine><input type=password value=hunter2 aria-label=Key><button>T</button></li></ul>", "yes", []),
        ("<ul><li><span role=status>Only this</span><button>T</button></li></ul>", "yes", ["Only this"]),
        ("<div style='width:200px'><h3>Anna</h3><form><button>T</button></form></div>", "no", ["Anna"]),
        // Alone in its item.
        ("<ul><li><button>T</button></li><li>Pear</li></ul>", "yes", []), ("<ul><li><button>T</button></li></ul>", "yes", []),
        ("<ul><li><input type=checkbox><button>T</button></li><li>Pear</li></ul>", "yes", nil),
        ("<div role=dialog aria-live=assertive>Delete Anna? <button>T</button></div>", "no", ["Delete Anna?"]),
        ("<div role=dialog>Delete <iframe srcdoc=Anna></iframe><button>T</button><button>Other</button></div>", "no", ["Delete", "Anna"]),
        ("<main><h3>One</h3><button>T</button><h3>Two</h3><button>T</button></main>", "unknown", nil),
        ("<p>Page</p><button>T</button><button>Other</button>", "no", []),
        ("<div><button>Save</button></div><div><button>T</button></div>", "no", []),
        ("<div id=root><button>Over</button><div><button>T</button></div></div><div id=portal><button>T</button></div>", "no", []),
        ("<div role=dialog>Delete Anna? <button>T</button></div><button>T</button>", "no", ["Delete Anna?"]),
        ("<form style='width:50px'>Name <button>T</button></form>", "no", ["Name"]),
    ] as [(String, String, [String]?)])
    func theTextsAroundTheTargetAreFound(html: String, inItem: String, texts: [String]?) async throws {
        let page = try await ScriptPage(html)
        let around = try await page.read("return r.signals('\(try await page.token("T"))')")
        #expect(around["inItem"]?.string == inItem)
        #expect(around["texts"]?.array?.compactMap(\.string) == texts, "\(around)")
    }

    /// A frame of another site shows a person something that nobody here can read. One that shows nothing does not matter.
    @Test(arguments: [
        ("style='width:200px;height:50px'", nil), ("title=Order style='width:200px;height:50px'", nil), ("style='display:none'", ["Delete?"]),
        ("style='width:1px;height:1px;border:0'", ["Delete?"]), ("style='visibility:hidden'", ["Delete?"]),
    ] as [(String, [String]?)])
    func aFrameThatCannotBeReadMakesTheTextsUnknown(attributes: String, texts: [String]?) async throws {
        for (open, close) in [("<div role=dialog>", "</div>"), ("<ul><li>", "</li><li>Other</li></ul>")] {
            let page = try await ScriptPage("\(open)Delete? <iframe sandbox srcdoc='<p>Anna</p>' \(attributes)></iframe><button>T</button>\(close)")
            let around = try await page.read("return r.signals('\(try await page.token("T"))')")
            #expect(around["texts"]?.array?.compactMap(\.string) == texts, "\(open)")
        }
    }

    /// Every level around the target is read anew, so all of them share one limit. Beyond it the texts are unknown.
    @Test func manyLevelsAroundTheTargetAreReadWithinALimit() async throws {
        let nest = "for (let i = 0, n = box; i < 300; i++) { const d = document.createElement('div'); d.append(LEVEL); n.append(d); n = d; if (i == 299) n.append(b) }"
        for (role, level, isKnown) in [("dialog", "'t' + i", true), ("none", "document.createElement('i')", false)] {
            let page = try await ScriptPage("<div id=box role=\(role)></div><button id=b>T</button>")
            try await page.page(nest.replacingOccurrences(of: "LEVEL", with: level))
            let around = try await page.read("return r.signals('\(try await page.token("T"))')")
            let texts = around["texts"]?.array?.compactMap(\.string)
            #expect(texts?.count == (isKnown ? 300 : nil) && texts?.first == (isKnown ? "t299" : nil), "\(role)")
        }
    }

    /// The texts around a control on a long page are read all the same: unknown ones would mean that it is refused.
    @Test(arguments: [
        "for (let i = 0; i < 1600; i++) box.insertAdjacentHTML('beforeend', '<a href=https://a.test/' + i + '>Link ' + i + '</a> ')",
        "const a = document.createElement('article'); a.innerHTML = '<p>' + 'word '.repeat(6000) + '</p>'; box.before(a); a.append(box)",
    ])
    func aLongPageDoesNotMakeTheTextsUnknown(build: String) async throws {
        let page = try await ScriptPage("<div id=box><p>Near <a href=https://a.test/x>T</a></p></div>")
        try await page.page(build)
        let around = try await page.read("return r.signals('\(try await page.token("T"))')")
        #expect(around["texts"]?.array?.first == "Near" && around["inItem"] != "unknown")
    }

    /// Only a plain link of the same site, also in an item. One that leads nowhere is a button for a script.
    @Test(arguments: [
        ("<a href=/x>T</a>", true), ("<p>See <a href=https://page.test/y?a=1>T</a></p>", true), ("<a href='#k'>T</a><p id=k>x</p>", true),
        ("<a href=https://a.test/x>T</a>", false), ("<a href=http://page.test/x>T</a>", false), ("<a href=/x role=button>T</a>", false),
        ("<a href=/x role=link>T</a>", false), ("<ul><li><a href=/x>T</a></li></ul>", true), ("<table><tr><td><a href=/x>T</a></table>", true),
        ("<ul role=dialog><li><a href=/x>T</a></li></ul>", false), ("<form><ul><li><a href=/x>T</a></li></ul></form>", false),
        ("<div role=dialog>Sure? <a href=/x>T</a></div>", false), ("<dialog open><a href=/x>T</a></dialog>", false),
        ("<form><a href=/x>T</a></form>", false), ("<details open><a href=/x>T</a></details>", false),
        ("<a href='#'>T</a>", false), ("<a href='#gone'>T</a>", false), ("<a href=''>T</a>", false), ("<a href='#%E0%A4%A'>T</a>", false),
        ("<a href=/x ping=/y>T</a>", false), ("<button>T</button>", false),
    ])
    func onlyAPlainLinkOfTheSiteIsFollowed(html: String, isLink: Bool) async throws {
        let page = try await ScriptPage(html, at: URL(string: "https://page.test/x0"))
        #expect(try await page.read("return r.signals('\(try await page.token("T"))')")["isLink"] == .bool(isLink))
    }

    @Test(arguments: [
        ("<a href=/account/delete?id=1#now>T</a>", "/account/delete?id=1#now"), ("<svg><a href=/logout><text y=9>T</text></a></svg>", "/logout"),
        ("<a href=mailto:kim>T</a>", "kim"), ("<button>T</button>", nil),
    ] as [(String, String?)])
    func theAddressOfALinkIsTold(html: String, address: String?) async throws {
        let page = try await ScriptPage(html, at: URL(string: "https://page.test/x0"))
        #expect(try await page.read("return r.signals('\(try await page.token("T"))')")["linkAddress"] == address.map { .string($0) } ?? .null)
    }

    @Test(arguments: [
        ("<a href=/x title='Delete it'>T</a>", "Delete it"), ("<a href=/x>T<img alt=Remove width=9 height=9></a>", "Remove"),
        ("<a href=/x>T</a>", nil), ("<button title=Delete>T</button>", nil),
    ] as [(String, String?)])
    func whatALinkSaysBesidesItsTextIsTold(html: String, title: String?) async throws {
        let page = try await ScriptPage(html, at: URL(string: "https://page.test/x0")), token = try await page.token(html.contains("alt=") ? "T Remove" : "T")
        #expect(try await page.read("return r.signals('\(token)')")["linkTitle"] == title.map { .string($0) } ?? .null)
    }

    @Test func theLastItemOfAListStaysOne() async throws {
        let page = try await ScriptPage("""
            <div id=list><div><h3>One</h3><button>T</button></div><div><h3>Two</h3><button>T</button></div></div>
            <div id=other><div><h3>Three</h3><button>T2</button></div></div>
            """)
        func around(_ label: String) async throws -> JSONValue? {
            try await page.read("return r.signals('\(try await page.token(label))')")
        }
        #expect(try await around("T")?["texts"] == ["One"])
        try await page.page("list.firstChild.remove()")
        #expect(try await around("T")?["texts"] == ["Two"], "the one that was not asked about")
        try await page.page("list.innerHTML = '<div><h3>Two</h3><button>T</button></div>'")
        #expect(try await around("T")?["inItem"] == "yes", "drawn anew")
        #expect(try await around("T2")?["inItem"] == "no")
    }

    @Test(arguments: [
        ("<dialog id=box>Sure? <button>T</button></dialog><script>box.showModal()</script>", "yes"),
        ("<dialog open>Sure? <button>T</button></dialog>", "yes"),
        ("<div popover id=box><p><button>T</button></p></div><script>box.showPopover()</script>", "yes"),
        ("<dialog id=box>Sure? <div id=host></div></dialog><script>box.show();host.attachShadow({mode:'open'}).innerHTML='<button>T</button>'</script>", "yes"),
        ("<button>T</button>", "no"), ("<div role=dialog aria-modal=true>Sure? <button>T</button></div>", "no"),
        ("<div role=toolbar><button>T</button></div>", "no"),
        ("<dialog id=box style='width:100vw;height:100vh;max-width:none;max-height:none'><button>T</button></dialog><script>box.showModal()</script>", "no"),
    ])
    func onlyARealDialogCounts(html: String, answer: String) async throws {
        let page = try await ScriptPage(html)
        #expect(try await page.read("return r.signals('\(try await page.token("T"))')")["inDialogOrBar"]?.string == answer)
    }

    /// An empty text says that the button shows none. Null says that something in it could not be read.
    @Test(arguments: [
        ("<button aria-label=Close><svg width=20 height=20></svg></button>", "Close", ""), ("<button><svg width=20 height=20></svg></button>", nil, ""),
        ("<button aria-label=Close><img src=x width=20 height=20></button>", "Close", ""), ("<button aria-label=X>Close</button>", "X", "Close"),
        ("<button>Pay <iframe srcdoc=all width=20 height=20></iframe></button>", "Pay", nil),
        ("<div role=button aria-label=Pay>Pay <input type=password value=hunter2></div>", "Pay", nil),
        ("<button aria-label=Pay><iframe srcdoc=x style='display:none'></iframe></button>", "Pay", ""),
    ] as [(String, String?, String?)])
    func aButtonWithoutTextIsNotAnUnreadOne(html: String, label: String?, text: String?) async throws {
        let page = try await ScriptPage(html)
        let token = try #require(try await page.observe().first { $0["role"] == "button" }?["token"]?.string)
        let signals = try await page.read("return r.signals('\(token)')")
        #expect(signals["label"] == label.map { .string($0) } ?? .null)
        #expect(signals["text"] == text.map { .string($0) } ?? .null)
    }

    @Test func signalsNameTheFormAndItsDefaultButton() async throws {
        let page = try await ScriptPage("""
            <form method=post><input aria-label=Card autocomplete="billing cc-number"><input type=password aria-label=Pin>
            <button type=button>Help</button><button>결제</button><button>Later</button></form><button>Alone</button>
            """)
        func signals(_ label: String) async throws -> JSONValue {
            try await page.read("return r.signals('\(try await page.token(label))')")
        }
        let pay = try await signals("결제")
        #expect(pay["isDefault"] == true && pay["submits"] == true)
        #expect(pay["form"] == ["opensAddress": false, "asksPassword": true, "asksPayment": true, "defaultLabel": "결제"])
        #expect(try await signals("Later")["isDefault"] == false)
        #expect(try await signals("Help")["submits"] == false)
        #expect(try await signals("Card")["form"]?["defaultLabel"] == "결제")
        #expect(try await signals("Alone")["form"] == .null)
    }

    @Test(arguments: [
        ("<form action=https://a.test/s><input name=q><button>Go</button></form>", true),
        ("<form action=https://a.test/s target=_blank><button formaction=https://b.test/ formmethod=get>Go</button></form>", true),
        // Without a method or an address the page itself is named, and a script sends the form.
        ("<form><input name=q><button>Go</button></form>", false), ("<form action=''><button>Go</button></form>", false),
        ("<form action=https://a.test/s method=post><button>Go</button></form>", false),
        ("<form action=https://a.test/s><button formmethod=post>Go</button></form>", false),
        ("<form action=https://a.test/s><button formaction='javascript:0'>Go</button></form>", false),
        ("<form action=javascript:0><button>Go</button></form>", false), ("<form action=https://a.test/s target=menu><button>Go</button></form>", false),
        ("<form action=https://a.test/s><button formtarget=menu>Go</button></form>", false),
        ("<form action=https://a.test/s><input type=password><button>Go</button></form>", false),
        ("<form action=https://a.test/s><input type=file><button>Go</button></form>", false),
        ("<form action=https://a.test/s><input autocomplete=cc-number><button>Go</button></form>", false),
        ("<form action=https://a.test/s method=post><input name=method value=get><button>Go</button></form>", false),
    ])
    func onlyAWrittenGETAddressCountsAsALink(html: String, opens: Bool) async throws {
        let page = try await ScriptPage(html)
        let form = try await page.read("return r.signals('\(try await page.token("Go"))').form")
        #expect(form["opensAddress"] == .bool(opens))
    }

    @Test func thePointerAimsOnlyAtWhatItReaches() async throws {
        let page = try await ScriptPage("""
            <button style="position:absolute;left:10px;top:10px;width:100px;height:40px">Under</button>
            <div id=cover style="position:absolute;left:0;top:0;width:200px;height:200px">Cover</div>
            <button style="position:absolute;top:3000px">Below</button>
            """)
        let under = try await page.token("Under"), below = try await page.token("Below")
        let covered = try await page.read("return r.aim({token: '\(under)'}, 'press')")
        #expect(covered["problem"] == "other" && covered["others"]?.array?.first?["label"] == "Cover")
        #expect(try await page.read("return r.aim({token: '\(below)'}, 'press')")["problem"] == "offscreen")
        try await page.page("cover.remove()")
        let aim = try await page.read("return r.aim({token: '\(under)'}, 'press')")
        #expect(aim["problem"] == nil && aim["frame"] == "none" && aim["draggable"] == false)
        // The last check looks at the same point again.
        #expect(try await page.read("return r.confirm('\(under)', 60, 30, 'press')") == ["frame": "none", "same": true])
        #expect(try await page.read("return r.confirm('\(under)', 400, 300, 'press')")["problem"] == "other")
    }

    /// Each control fills the same place; the pointer is in its middle. T is the one that is reached.
    @Test(arguments: [
        ("<button>T</button>", nil), ("<button><b>T</b></button>", nil), ("<button><h3 role=presentation>T</h3></button>", nil), ("<button aria-label='T now'>T</button>", nil), ("<div role=dialog tabindex=-1><button class=in>T</button></div>", nil),
        ("<a href=https://a.test/x>T</a>", nil), ("<a href=https://a.test/x target=_blank>T</a>", nil), ("<input aria-label=T>", nil),
        // A picture beside the words, an empty pseudo element and upper case by style change nothing.
        ("<button style='text-transform:uppercase'><svg width=20 height=20><circle r=9 /></svg>T</button>", nil),
        ("<style>.e::after{content:'';position:absolute;inset:0}</style><button class=e>T</button>", nil),
        ("<label>x<input aria-label=T class=in></label>", nil),
        // Something else takes part, or it is no button and no link.
        ("<a href=https://a.test/x><button class=in>T</button></a>", "otherParts"), ("<button><a href=https://a.test/x class=in>T</a></button>", "otherParts"),
        ("<div role=button>T</div>", "otherParts"), ("<div contenteditable><button contenteditable=false class=in>T</button></div>", "otherParts"),
        ("<label>T<input type=checkbox style='position:absolute;left:300px'></label>", "otherParts"), ("<p>T</p>", "otherParts"),
        ("<button id=k>T</button><label for=k style='left:300px'>x</label>", "otherParts"), ("<details><summary>T</summary></details>", "otherParts"),
        ("<label><a xlink:href=#x class=in>T</a><input type=checkbox style='position:absolute;left:300px'></label>", "otherParts"),
        ("<button popovertarget=k>T</button><div id=k popover style='left:300px'></div>", "otherParts"), ("<input type=button value=T>", "otherParts"),
        ("<svg><a href=https://a.test/x><text y=50 font-size=50>T</text></a></svg>", "otherParts"), ("<button><span role=img>T</span></button>", "otherParts"),
        ("<button>T<input style='pointer-events:none;width:9px'></button>", "otherParts"), ("<button>T<span tabindex=0></span></button>", "otherParts"),
        // It does more than open an address.
        ("<a href=https://a.test/x ping=/y>T</a>", "otherAddress"), ("<a href=https://a.test/x target=menu>T</a>", "otherAddress"),
        ("<base target=menu><a href=https://a.test/x>T</a>", "otherAddress"), ("<a href=https://a.test/x download>T</a>", "otherAddress"),
        ("<a href=mailto:a>T</a>", "otherAddress"), ("<a href=javascript:0>T</a>", "otherAddress"),
        // A person sees no words, or others than those that were read.
        ("<button aria-label=T></button>", "notReadable"), ("<button aria-label=T>Pay</button>", "notReadable"),
        ("<button aria-label=T><svg width=20 height=20><circle r=9 /></svg></button>", "notReadable"), ("<button aria-label=T><img alt=Pay></button>", "notReadable"),
        ("<button style='color:rgba(0,0,0,0)'>T</button>", "notReadable"), ("<button><span style='opacity:0'>T</span></button>", "notReadable"),
        ("<button><span style='position:absolute;clip:rect(0,0,0,0)'>T</span></button>", "notReadable"), ("<button type=reset>T</button>", "otherParts"),
        ("<button><span style='display:inline-block;width:0;overflow:hidden'>T</span></button>", "notReadable"),
        ("<button><i style='display:block;height:0;overflow:hidden'><span>T</span></i></button>", "notReadable"),
        ("<button><span style='font-size:0'>T</span></button>", "notReadable"), ("<button style='text-indent:-999px;overflow:hidden'>T</button>", "notReadable"),
        ("<style>.e::before{content:'Pay'}</style><button class=e>T</button>", "notReadable"),
        ("<style>.e::before{content:attr(id)}</style><button><i id=Pay class=e></i>T</button>", "notReadable"),
        ("<button><span style=\"display:list-item;list-style:'Pay' inside\">T</span></button>", "notReadable"),
    ] as [(String, String?)])
    func onlyAPlainControlThatStandsAloneIsProven(html: String, unproven: String?) async throws {
        let page = try await ScriptPage("""
            <style>body>*{position:absolute;left:0;top:0;width:200px;height:100px;display:block;margin:0}.in,summary{display:block;width:200px;height:100px}</style>\(html)
            """)
        let seen = try await page.read("const a = r.aim({x: 100, y: 50}, 'press'); return a.problem ? a : r.signals(a.judged)")
        #expect(seen["unproven"] == unproven.map { .string($0) } ?? .null, "\(seen)")
        if unproven == nil { #expect(seen["label"]?.string?.hasPrefix("T") == true) }
    }

    /// Every fact that a rating used is compared once more, also where the pointer reaches the same control.
    @Test(arguments: [
        "b.textContent = 'Pay'", "b.setAttribute('formaction', '/pay')", "f.method = 'post'", "b.type = 'button'", "d.close(); d.setAttribute('role', 'dialog')",
        "b.setAttribute('aria-label', 'Pay')", "b.append(document.createElement('input'))", "const l = document.createElement('li'); d.append(l); l.append(b)",
    ])
    func aFactThatChangedStopsThePress(change: String) async throws {
        let page = try await ScriptPage("<dialog id=d open><form id=f><button id=b>Save</button></form></dialog>")
        let aim = try await page.read("const a = r.aim({token: '\(try await page.token("Save"))'}, 'press'); r.signals(a.judged); return a")
        let look = "return r.confirm('\(aim["token"]?.string ?? "")', \(aim["x"]?.number ?? 0), \(aim["y"]?.number ?? 0), 'press', '\(aim["judged"]?.string ?? "")')"
        #expect(try await page.read(look)["same"] == true)
        try await page.page(change)
        let now = try await page.read(look)
        #expect(now["same"] == false || now["problem"] != nil, "\(now)")
    }

    @Test(arguments: [
        ("document.title = 'Other'", "changed"), ("history.replaceState(0, '', '#x')", "changed"), ("d.showModal()", "changed"), ("t.focus()", "changed"),
        ("0", nil),
    ] as [(String, String?)])
    func aKeyWithNothingFocusedNeedsTheSamePage(change: String, problem: String?) async throws {
        let page = try await ScriptPage("<title>Letter</title><input id=t><dialog id=d>Sure?</dialog><img name=title>")
        let bare = try #require(try await page.read("globalThis.before = r.unfocusedPage(); return globalThis.before").string)
        #expect(bare.contains("Letter"))
        try await page.page(change)
        #expect(try await page.read("return r.confirmFocus(null, true, null, globalThis.before)")["problem"]?.string == problem)
    }

    @Test func eventsOfThePageItselfProveNothing() async throws {
        let page = try await ScriptPage("<button id=b onclick=\"b.textContent='Done'\">Go</button>")
        let go = try await page.token("Go")
        try await page.read("return r.arm('\(go)', 'click', {present: true, text: 'Later', within: null})")
        try await page.read("return r.confirm('\(go)', 5, 5, 'press')")
        try await page.page("b.click()")
        let report = try await page.read("return r.proof()")
        #expect(report["by"] == .null && report["arrived"] == false)
    }

    @Test func anExpectedConditionProvesOnlyWhenItWasFalse() async throws {
        let page = try await ScriptPage("<button>Go</button><p id=out>old</p>")
        let go = try await page.token("Go")
        for (text, by) in [("old", JSONValue.null), ("new", "expect")] {
            try await page.page("out.textContent = 'old'")
            try await page.read("return r.arm('\(go)', 'click', {present: true, text: '\(text)', within: null})")
            try await page.read("return r.confirm('\(go)', 5, 5, 'press')")
            try await page.page("out.textContent = 'old new'")
            #expect(try await page.read("return r.proof()")["by"] == by)
        }
    }

    @Test func aPageThatIsLoadingIsNotCalledEmpty() async throws {
        let page = try await ScriptPage("<p>Here</p>")
        #expect(try await page.judge("Gone", present: false) == "holds")
        try await page.page("document.open(); document.write('<p>next')")
        #expect(try await page.judge("Gone", present: false) == "unknown")
        try await page.page("document.close()")
    }

    @Test func aWaitEndsWithTheChange() async throws {
        let page = try await ScriptPage("<p id=out>wait</p>")
        try await page.read("globalThis.waiting = r.untilHolds('w', {present: true, text: 'ready', within: null}); return null")
        try await page.page("out.textContent = 'ready'")
        #expect(try await page.read("return globalThis.waiting") == "holds")
        try await page.read("globalThis.waiting = r.untilHolds('w', {present: true, text: 'never', within: null}); r.cancel('w'); return null")
        #expect(try await page.read("return globalThis.waiting") == .null)
    }

    @Test func textMustArriveExactly() async throws {
        let page = try await ScriptPage("<input id=f value='ab' maxlength=20><div id=e contenteditable>hi</div>")
        try await page.page("f.focus(); f.setSelectionRange(1, 1)")
        #expect(try await page.read("return r.prepareText(null, '\("한글".decomposedStringWithCanonicalMapping)')") == [:])
        #expect(try await page.read("return r.textArrived()") == false)
        try await page.page("f.value = 'a한글b'")
        #expect(try await page.read("return r.textArrived()") == true)
        try await page.page("f.value = 'a한글b!'")
        #expect(try await page.read("return r.textArrived()") == false)
        try await page.page("f.readOnly = true")
        #expect(try await page.read("return r.prepareText(null, 'x')")["problem"] == "notEditable")
        try await page.page("e.focus(); getSelection().collapse(e.firstChild, 1)")
        try await page.read("return r.prepareText(null, ' ')")
        try await page.page("e.textContent = 'h\\u00a0i'")
        #expect(try await page.read("return r.textArrived()") == true)
        try await page.page("e.blur()")
        #expect(try await page.read("return r.prepareText(null, 'x')")["problem"] == "unfocused")
    }
}
