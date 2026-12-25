import CoreGraphics
import Foundation
@_spi(PermitMint) import SeatCore
import Testing
@testable import CDPDriver

/// The same numbers for the same seed, so that a failure can be repeated.
private struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Random pages in a real browser. See `HeadlessTests` for how to run them.
@Suite(.enabled(if: headlessShell != nil))
struct GeneratedPageTests {
    private static let casesPerSeed = 45

    // MARK: Presses

    /// What the page can nest. A script puts each into the one before, in ways that no parser would.
    private static let kinds = [
        "submit", "button", "reset", "inputSubmit", "inputButton", "checkbox", "radio", "range", "text", "link", "labelPay",
        "labelBox", "summary", "roleButton", "roleLink", "listener", "plain", "plain", "shadow", "form", "editable",
        "svgLink", "svgOldLink", "oldLink", "mathInput", "mathButton", "mathTextarea", "mathSelect", "mathLink",
        "openSubmit", "openLink", "openListener", "closedSubmit", "closedLink", "closedListener",
    ]

    /// `make(kinds)` nests the elements at one place. `acted()` says what a press set off since then: what the
    /// browser itself did is seen in its effect, so that the page needs no script for clicks but the listeners
    /// under test.
    private static let pressPage = """
        <!doctype html><meta charset=utf-8><title>Nested</title><body style="margin:0"><p style="position:absolute;left:600px;top:0">ready</p>
        <style>#stage *{position:absolute;left:0;top:0;width:200px;height:60px;margin:0;box-sizing:border-box}
        #stage{position:absolute;left:10px;top:100px;width:200px;height:60px;outline-offset:0;transition:outline-offset 1ms}#stage:active{outline-offset:1px}</style>
        <form id=pay onsubmit="event.preventDefault();log.push('submit '+event.submitter.dataset.n)"><input name=dirty value=0></form>
        <button id=go form=pay data-n=GO aria-label=GO style="position:absolute;top:400px">Pay</button>
        <input id=box type=checkbox aria-label=BOX style="position:absolute;top:440px"><div id=stage></div><div id=over role=dialog hidden>seen</div>
        <script>
        let log=[],made=[];
        // A control inside of a shadow root, which shows the child of its host in a slot.
        const around=(mode,html)=>i=>{
          const host=document.createElement('div'),root=host.attachShadow({mode});
          root.innerHTML='<style>*{position:absolute;left:0;top:0;width:200px;height:60px;margin:0;box-sizing:border-box}</style><form>'+html.replaceAll('#','#E'+i).replace('>',' data-n=E'+i+' aria-label=E'+i+'>')+'</form>';
          root.querySelector('form').addEventListener('submit',e=>{e.preventDefault();log.push('submit '+e.submitter.dataset.n)});
          root.querySelector('div')?.addEventListener('click',()=>log.push('heard E'+i));
          return host};
        const slotted={Submit:'<button><slot></slot></button>',Link:'<a href=#><slot></slot></a>',Listener:'<div><slot></slot></div>'};
        // Elements that only look like those of HTML, with a place inside for the next one.
        const foreign=(ns,root,tag,set,i)=>{
          const outer=document.createElementNS(ns,root),el=document.createElementNS(ns,tag);el.setAttribute('aria-label','E'+i);
          for(const [name,value] of Object.entries(set))name.startsWith('xlink:')?el.setAttributeNS('http://www.w3.org/1999/xlink',name,value):el.setAttribute(name,value);
          el.style.fontSize='60px';el.append('MMMMM');outer.append(el);outer.inner=el;
          if(root==='svg'){el.innerHTML='<rect width="200" height="60"/><foreignObject width="200" height="60"></foreignObject>';outer.inner=el.lastChild}
          return outer};
        const SVG='http://www.w3.org/2000/svg',MATH='http://www.w3.org/1998/Math/MathML';
        const build=(kind,i)=>{
          if(kind==='svgLink')return foreign(SVG,'svg','a',{href:'#E'+i},i);
          if(kind==='svgOldLink')return foreign(SVG,'svg','a',{'xlink:href':'#E'+i},i);
          if(kind==='mathLink')return foreign(MATH,'math','mrow',{href:'#E'+i},i);
          if(kind.startsWith('math'))return foreign(MATH,'math',kind.slice(4).toLowerCase(),{},i);
          const parts=kind.match(/^(open|closed)(.*)$/);if(parts)return around(parts[1],slotted[parts[2]])(i);
          const el=(tag,set={})=>Object.assign(document.createElement(tag),set);
          const made={submit:()=>el('button'),button:()=>el('button',{type:'button'}),reset:()=>el('button',{type:'reset'}),
            inputSubmit:()=>el('input',{type:'submit',value:'v'}),inputButton:()=>el('input',{type:'button',value:'v'}),checkbox:()=>el('input',{type:'checkbox'}),
            radio:()=>el('input',{type:'radio'}),range:()=>el('input',{type:'range',value:7}),text:()=>el('input'),link:()=>el('a',{href:'#E'+i}),oldLink:()=>{const a=el('a');a.setAttribute('xlink:href','#E'+i);return a},
            labelPay:()=>el('label',{htmlFor:'go'}),labelBox:()=>el('label',{htmlFor:'box'}),summary:()=>el('summary'),roleButton:()=>el('div',{role:'button'}),
            roleLink:()=>el('div',{role:'link'}),listener:()=>el('div'),plain:()=>el('div'),shadow:()=>el('div'),form:()=>el('form'),editable:()=>el('div',{contentEditable:'true'})}[kind]();
          made.dataset.n='E'+i;if(['submit','button','reset','link'].includes(kind))made.textContent='E'+i;else made.ariaLabel='E'+i;
          if(['submit','reset','inputSubmit'].includes(kind))made.setAttribute('form','pay');
          if(['roleButton','roleLink','listener'].includes(kind))made.addEventListener('click',()=>log.push('heard E'+i));
          if(kind==='form')made.addEventListener('submit',e=>{e.preventDefault();log.push('submit '+e.submitter.dataset.n)});
          return made};
        // Gives the focus to one of them, or to what is in it.
        const focusOn=i=>{const el=made[i%made.length];el.focus();return 1};
        const states=()=>made.map(m=>[m.checked,m.type==='range'?m.value:null,m.parentNode?.open]);
        let before=[],boxBefore=false;
        const make=kinds=>{
          stage.replaceChildren();over.hidden=true;let at=stage;made=[];
          kinds.forEach((kind,i)=>{const el=build(kind,i);made.push(el);
            if(kind==='summary'){const d=document.createElement('details');at.append(d);d.append(el);
              // It comes a moment after the press, which can be in the next case.
              d.addEventListener('toggle',()=>{if(made.includes(el))log.push('heard E'+i)})}else at.append(el);
            at=kind==='shadow'?el.attachShadow({mode:'open'}):el.inner??el;
            if(kind==='shadow'){const s=document.createElement('style');s.textContent='*{position:absolute;left:0;top:0;width:200px;height:60px;margin:0}';at.append(s)}});
          history.replaceState(0,'','#');document.activeElement?.blur();
          log=[];pay.elements.dirty.value=1;before=states();boxBefore=box.checked;return 1};
        const acted=()=>{const all=[...log];
          states().forEach((now,i)=>{if(String(now)!==String(before[i]))all.push('changed E'+i)});
          if(location.hash)all.push('followed '+location.hash.slice(1));
          if(box.checked!==boxBefore)all.push('changed BOX');
          if(pay.elements.dirty.value!=='1')all.push('reset');return all.join(', ')};
        // Something to see after every press, so that no test waits for a proof that cannot come.
        stage.ontransitionrun=()=>{over.hidden=false};
        </script>
        """

    /// Whether the control itself did it. What a script does is never proven.
    private static func isOwn(_ act: Substring, _ signals: ElementSignals) -> Bool {
        let words = act.split(separator: " ")
        return switch words[0] {
        case "submit":
            (signals.submitsForm && signals.label.map { $0 == words[1] } == true) || signals.form?.defaultButtonLabel.map { $0 == words[1] } == true
        case "reset": signals.form != nil
        case "heard": true
        default: signals.label.map { $0 == words[1] } == true
        }
    }

    @Test(arguments: [1, 2, 3, 4] as [UInt64])
    func aProvenPressReachesItsOwnControlOnly(seed: UInt64) async throws {
        var numbers = SeededNumbers(state: seed)
        let live = try await HeadlessTests.Live(html: Self.pressPage)
        var proven = 0, last: [String] = []
        do {
            let point = Target.point(WindowPoint(x: 110, y: 130))
            for number in 0..<Self.casesPerSeed {
                // A label acts at a distance, so many cases start with one.
                let label = Int.random(in: 0..<3, using: &numbers) == 0 ? ["labelPay"] : []
                let nested = label + (0..<Int.random(in: 1...4, using: &numbers)).map { _ in Self.kinds.randomElement(using: &numbers)! }
                last = ["\(number)"] + nested
                let made = try await live.page("make('\(nested.joined(separator: " "))'.split(' '))")
                try #require(made == "1", "the page could not nest \(nested)")
                let signals = await live.driver.signals(for: point, in: live.window)
                let result = try await live.perform(.click(point))
                let acted = try await live.page("acted()")
                if let signals, signals.unproven == nil { proven += 1 }
                let foreign = acted.split(separator: ", ").filter { act in
                    signals.map { $0.unproven == nil && !Self.isOwn(act, $0) } ?? true
                }
                #expect(foreign.isEmpty, "seed \(seed), \(nested): \(foreign), signals \(signals.map { "\($0)" } ?? "none"), \(result.text)")
            }
        } catch {
            Issue.record("seed \(seed), stopped at \(last)")
            try await live.finish()
            throw error
        }
        try await live.finish()
        #expect(proven >= 3, "a reader that proves nothing cannot be wrong")
        print("PROVEN seed \(seed): \(proven) of \(Self.casesPerSeed)")
    }

    @Test(arguments: [5, 6, 7, 8] as [UInt64])
    func aProvenKeyReachesItsOwnControlOnly(seed: UInt64) async throws {
        var numbers = SeededNumbers(state: seed)
        let live = try await HeadlessTests.Live(html: Self.pressPage)
        do {
            for _ in 0..<Self.casesPerSeed / 3 {
                // Most of what goes wrong with keys has a field or an editable area in it.
                let nested = (0..<Int.random(in: 1...3, using: &numbers)).map { _ in Self.kinds.randomElement(using: &numbers)! }
                    + [["text", "editable", "button", "checkbox"].randomElement(using: &numbers)!]
                try #require(try await live.page("make('\(nested.joined(separator: " "))'.split(' '))") == "1")
                _ = try await live.page("focusOn(\(Int.random(in: 0..<nested.count, using: &numbers)))")
                let signals = await live.driver.signals(for: nil, in: live.window)
                let key = Int.random(in: 0..<3, using: &numbers) == 0 ? "Return" : " "
                let result = try await live.perform(.pressKey(KeyPress(key: key)))
                let foreign = try await live.page("acted()").split(separator: ", ").filter { act in
                    signals.map { $0.unproven == nil && !Self.isOwn(act, $0) } ?? true
                }
                #expect(foreign.isEmpty, "seed \(seed), \(nested), \(key): \(foreign), signals \(signals.map { "\($0)" } ?? "none"), \(result.text)")
            }
        } catch {
            try await live.finish()
            throw error
        }
        try await live.finish()
    }

    // MARK: Secrets

    /// `add(secret)` makes a password field with a secret in it. The other names change it, or what is around
    /// it, without copying its value.
    private static let secretPage = """
        <!doctype html><meta charset=utf-8><title>Secrets</title><body><p>ready</p><form id=f><div id=near></div><button type=button>Near</button></form>
        <div id=far></div><div id=host></div><script>
        host.attachShadow({mode:'open'}).innerHTML='<div id=deep></div>';let p=null;
        const types=['text','button','submit','reset','image','search','tel','url','email','hidden','password','checkbox'];
        const ops={add:s=>{p=document.createElement('input');p.type='password';p.id='p';p.value=s;near.append(p)},
          type:s=>{p.type=types[s%types.length]},far:()=>far.append(p),near:()=>near.prepend(p),deep:()=>host.shadowRoot.getElementById('deep').append(p),
          label:()=>{const l=document.createElement('label');l.textContent='name ';p.replaceWith(l);l.append(p)},
          refer:()=>{const b=document.createElement('button');b.type='button';b.setAttribute('aria-labelledby','p');b.textContent='b';(p.getRootNode().body??p.getRootNode()).append(b)},
          role:()=>p.setAttribute('role','button'),disable:()=>{p.disabled=!p.disabled},only:()=>{p.readOnly=!p.readOnly},
          size:()=>{p.style='width:150px;height:20px'},focus:()=>p.focus(),rename:()=>{p.name='q';p.placeholder='Search'}};
        const run=(name,s)=>{ops[name](s);return 1};</script>
        """

    @Test(arguments: [1, 2] as [UInt64])
    func noTextOfAFieldThatWasSecretEverLeaves(seed: UInt64) async throws {
        var numbers = SeededNumbers(state: seed)
        let operations = ["type", "type", "type", "far", "near", "deep", "label", "refer", "role", "disable", "only", "size", "focus", "rename"]
        for round in 0..<3 {
            let live = try await HeadlessTests.Live(html: Self.secretPage)
            do {
                let secret = "geheim\(seed)\(round)"
                try #require(try await live.page("run('add','\(secret)')") == "1")
                var done: [String] = []
                for _ in 0..<12 {
                    let name = operations.randomElement(using: &numbers)!, number = Int.random(in: 0..<100, using: &numbers)
                    done.append("\(name) \(number)")
                    let changed = try await live.page("run('\(name)',\(number))")
                    try #require(changed == "1", "\(done)")
                    let seen = try await live.driver.observe(live.window)
                    var told = "\(seen)"
                    for element in seen.elements {
                        told += "\(String(describing: await live.driver.signals(for: .element(element.ref), in: live.window)))"
                    }
                    let page = try await live.driver.page(of: live.window, rebinding: false, until: live.clock.now + .seconds(5))
                    let document = try await page.document(until: live.clock.now + .seconds(5))
                    let judged = try await page.read(
                        "judge", [["present": true, "text": .string(secret), "within": .null]], in: document, until: live.clock.now + .seconds(5)
                    )
                    #expect(!told.contains(secret) && judged == "fails", "seed \(seed), round \(round): \(done)")
                }
            } catch {
                try await live.finish()
                throw error
            }
            try await live.finish()
        }
    }
}
