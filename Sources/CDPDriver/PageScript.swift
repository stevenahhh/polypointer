/// The reader that runs inside a leased page, in an isolated world: the page cannot see it or
/// change its functions. It only reads and listens; everything it does to a page goes through
/// protocol commands that the permit authorizes.
///
/// `source` is a function that takes a nonce and returns the reader. All methods return plain data.
enum PageScript {
    static let source = #"""
    (nonce) => {
      'use strict';
      const MAX_NODES = 30000, MAX_ELEMENTS = 1500, MAX_LABEL = 500, MAX_VALUE = 2000, MAX_TOKENS = 20000;
      const SKIPPED = new Set(['script', 'style', 'noscript', 'template', 'head', 'meta', 'link']);
      const FRAMES = new Set(['iframe', 'frame', 'object', 'embed', 'fencedframe']);
      const TEXT_INPUTS = new Set(['text', 'search', 'url', 'tel', 'email', 'number', 'password', 'date', 'time',
        'datetime-local', 'month', 'week', 'color']);
      const BUTTON_INPUTS = new Set(['button', 'submit', 'reset', 'image']);

      // MARK: Reading the DOM

      // A form answers with its fields and a document with its named elements before their own
      // properties do, in this world too: <input name=parentNode> hides the parentNode of its form. So
      // nothing in this script reads a property of a node from the node itself. `get` and `call` take
      // it from the prototypes, which belong to this world and hold no names of the page.
      const known = new WeakMap();
      const find = (object, name) => {
        const first = Object.getPrototypeOf(object);
        if (!known.has(first)) known.set(first, new Map());
        const names = known.get(first);
        if (!names.has(name)) {
          let proto = first, found;
          while (proto && !(found = Object.getOwnPropertyDescriptor(proto, name))) proto = Object.getPrototypeOf(proto);
          names.set(name, found);
        }
        return names.get(name);
      };
      const get = (object, name) => {
        const property = find(object, name);
        return property?.get ? Reflect.apply(property.get, object, []) : property?.value;
      };
      const call = (object, name, ...values) => Reflect.apply(get(object, name), object, values);
      const list = (collection) => {
        const length = collection ? get(collection, 'length') : 0;
        return Array.from({ length }, (_, index) => call(collection, 'item', index));
      };
      const attribute = (el, name) => call(el, 'getAttribute', name);
      const has = (el, name) => call(el, 'hasAttribute', name);
      const isElement = (node) => get(node, 'nodeType') === 1;
      const isText = (node) => get(node, 'nodeType') === 3;
      const tagOf = (el) => get(el, 'localName');
      const isFrame = (el) => FRAMES.has(tagOf(el));

      const parentOf = (node) => get(node, 'assignedSlot') || get(node, 'parentNode')
        || (get(node, 'nodeType') === 11 ? get(node, 'host') : null) || null;
      const contains = (outer, inner) => {
        for (let node = inner; node; node = parentOf(node)) if (node === outer) return true;
        return false;
      };
      const childrenOf = (el) => {
        const root = get(el, 'shadowRoot');
        if (root) return list(get(root, 'childNodes'));
        const assigned = tagOf(el) === 'slot' ? call(el, 'assignedNodes') : [];
        return assigned.length ? assigned : list(get(el, 'childNodes'));
      };
      const styleOf = (el) => get(get(el, 'ownerDocument'), 'defaultView').getComputedStyle(el);
      const squash = (text) => text.replace(/\s+/g, ' ').trim();
      const clip = (text, limit) => text === null ? null : text.toWellFormed().slice(0, limit).toWellFormed();
      const frameDocument = (el) => { try { return get(el, 'contentDocument') || null; } catch { return null; } };

      // MARK: Secure fields

      // What was a password field once stays secure, also when the page shows it as plain text.
      // `untold` holds the fields that the driver has not noted yet: it keeps them for a later reader.
      const everSecure = new WeakSet(), untold = [];
      const keepSecret = (el) => {
        if (everSecure.has(el)) return;
        everSecure.add(el);
        untold.push(el);
      };
      const isPassword = (el) => tagOf(el) === 'input' && get(el, 'type') === 'password';
      const masks = (style) => (style.webkitTextSecurity || 'none') !== 'none';
      const isSecret = (el) => {
        if (everSecure.has(el)) return true;
        const hint = (attribute(el, 'autocomplete') || '').toLowerCase();
        const secret = isPassword(el) || /\b(current|new)-password\b/.test(hint) || masks(styleOf(el));
        if (secret) keepSecret(el);
        return secret;
      };
      // A field with such a name probably holds a password that this reader never saw as one. Its value is not
      // read either, but as long as it is empty there is nothing to protect, and it can be filled.
      const SECRET_NAMES = /passw|passcode|passphrase|kennwort|contraseñ|mot de passe|비밀번호|암호|パスワード|密码|密碼|(?<![a-z])pwd?(?![a-z])/;
      // The last word says what the field holds. What stands in brackets only explains it.
      const HONEST_NAMES = /(?:hint|힌트|mail|mail address|메일|메일 주소|user|username|아이디)$/;
      const isSecretName = (text, isShown) => {
        const words = text.normalize('NFC').replace(/([a-z0-9])([A-Z])/g, '$1 $2').toLowerCase().replace(/[\s_.-]+/g, ' ').trim();
        // Cryptocurrency and a login without a password only contain the word. "Boarding pass" is a ticket.
        const isNamed = SECRET_NAMES.test(words.replace(/암호화|passwordless/g, ''))
          || (isShown ? /^pass$/ : /(?<!(?:boarding|season|day|travel|bus|rail|ski|guest|event) )(?<![a-z])pass$/).test(words);
        return isNamed && !HONEST_NAMES.test(words.replace(/\([^)]*\)|\[[^\]]*\]/g, '').trim());
      };
      const everNamed = new WeakSet();
      const isNamedSecret = (el) => {
        if (everNamed.has(el)) return true;
        const isPlain = tagOf(el) === 'textarea' || (tagOf(el) === 'input' && TEXT_INPUTS.has(get(el, 'type')) && get(el, 'type') !== 'email');
        const isNamed = isPlain && (['id', 'name'].some((name) => isSecretName(attribute(el, name) || '', false))
          || ['aria-label', 'placeholder'].some((name) => isSecretName(attribute(el, name) || '', true)));
        if (isNamed) everNamed.add(el);
        return isNamed;
      };
      const hides = (el) => isSecret(el) || isNamedSecret(el);
      // Whether no text may go in.
      const isClosed = (el) => isSecret(el) || (isNamedSecret(el) && get(el, 'value') !== '');

      // The one way by which text of the page leaves this reader, for labels, values, conditions and signals
      // alike: the text of a node, what a field or a button holds, or the words of an attribute. It alone knows
      // what is secret, and what a secret field holds comes out nowhere, whatever the field is by now. The words
      // that the page wrote about the field do come out. If the page itself copies a password into them, into a
      // clone or into any other element, that is not recognised.
      const textFrom = (node, name) => {
        if (!['data', 'value', 'text'].includes(name)) return attribute(node, name) || '';
        const closest = isElement(node) ? node : parentOf(node);
        if (closest && isElement(closest) && hides(closest)) return '';
        for (let at = closest; at; at = parentOf(at)) if (everSecure.has(at) || everNamed.has(at)) return '';
        return get(node, name) || '';
      };

      // Every document and open shadow root that was found. A change inside one of them reaches only an
      // observer of its own.
      const followed = new Set();
      const notice = (node) => {
        if (![1, 9, 11].includes(get(node, 'nodeType'))) return;
        for (const el of [...(isElement(node) ? [node] : []), ...list(call(node, 'querySelectorAll', '*'))]) {
          if (isPassword(el)) keepSecret(el);
          followInside(el);
        }
      };
      const passwords = new MutationObserver((records) => {
        for (const { type, target, oldValue, addedNodes } of records) {
          if (type === 'childList') addedNodes.forEach(notice);
          else if (tagOf(target) === 'input' && (oldValue?.toLowerCase() === 'password' || isPassword(target))) keepSecret(target);
        }
      });
      const follow = (root) => {
        if (followed.has(root)) return;
        followed.add(root);
        passwords.observe(root, { subtree: true, childList: true, attributeFilter: ['type'], attributeOldValue: true });
        notice(root);
      };
      const followInside = (el) => {
        const inner = [get(el, 'shadowRoot'), isFrame(el) ? frameDocument(el) : null];
        for (const root of inner) if (root) follow(root);
      };
      follow(document);
      // Nothing tells of a shadow root that is attached later, but the first event from inside it does.
      for (const name of ['pointerdown', 'mousedown', 'keydown', 'focusin', 'input', 'load']) {
        addEventListener(name, (event) => {
          for (const node of event.composedPath()) {
            if (node === window) continue;
            if (isElement(node)) followInside(node); else follow(node);
          }
        }, { capture: true, passive: true });
      }

      // MARK: Description of one element

      const isEditingHost = (el) => {
        const parent = get(el, 'parentElement');
        return get(el, 'isContentEditable') && !(parent && get(parent, 'isContentEditable'));
      };
      // The role, and whether the element has it by itself. A role from the attribute is a claim of the
      // page, and one that this reader made up says nothing.
      const NONE = [null, 'unknown'];
      const native = (role) => [role, 'native'];
      const roleAndOrigin = (el) => {
        const tag = tagOf(el), explicit = (attribute(el, 'role') || '').trim().split(/\s+/)[0].toLowerCase();
        if (tag === 'input') {
          const type = get(el, 'type');
          if (type === 'hidden') return NONE;
          if (TEXT_INPUTS.has(type)) return native('textfield');
          if (BUTTON_INPUTS.has(type)) return native('button');
          return native({ checkbox: 'checkbox', radio: 'radio', range: 'slider', file: 'file' }[type] || 'textfield');
        }
        if (tag === 'textarea' || isEditingHost(el)) return native('textfield');
        if (tag === 'select') return native('combobox');
        if (isFrame(el)) return native('iframe');
        if (explicit && explicit !== 'presentation' && explicit !== 'none') return [explicit.slice(0, 40), 'page'];
        if (tag === 'button' || tag === 'summary') return native('button');
        if (isLink(el)) return native('link');
        if (tag === 'img') return native('image');
        if (attribute(el, 'draggable') === 'true' || has(el, 'onclick') || get(el, 'tabIndex') >= 0) return ['group', 'unknown'];
        return NONE;
      };
      const roleOf = (el) => roleAndOrigin(el)[0];

      // What an input of the kind of a button shows, or null for any other element.
      const buttonText = (el) => {
        if (tagOf(el) !== 'input' || !BUTTON_INPUTS.has(get(el, 'type'))) return null;
        const type = get(el, 'type');
        return type === 'image' ? textFrom(el, 'alt') : textFrom(el, 'value') || { submit: 'Submit', reset: 'Reset' }[type] || '';
      };

      // The text a person sees in the element, without anything from a secure field.
      const visibleText = (root) => {
        let text = '', nodes = 0;
        const visit = (node, shown) => {
          if (++nodes > MAX_NODES || text.length > 20000) return;
          if (isText(node)) { if (shown) text += textFrom(node, 'data'); return; }
          if (!isElement(node) || SKIPPED.has(tagOf(node)) || isFrame(node)) return;
          const style = styleOf(node), button = buttonText(node);
          if (style.display === 'none' || hides(node)) return;
          if (button !== null) { text += ' ' + button + ' '; return; }
          if (['input', 'textarea', 'select'].includes(tagOf(node))) return;
          if (tagOf(node) === 'img') { text += ' ' + textFrom(node, 'alt') + ' '; return; }
          const block = !style.display.startsWith('inline') && style.display !== 'contents';
          if (block) text += ' ';
          for (const child of childrenOf(node)) visit(child, style.visibility === 'visible');
          if (block) text += ' ';
        };
        visit(root, true);
        return squash(text);
      };

      const nameOf = (el, role) => {
        const root = call(el, 'getRootNode');
        const ids = isElement(root) ? [] : (attribute(el, 'aria-labelledby') || '').split(/\s+/).filter(Boolean);
        const referenced = ids.map((id) => call(root, 'getElementById', id)).filter(Boolean);
        const named = squash(referenced.map(visibleText).join(' ')) || squash(textFrom(el, 'aria-label'))
          || squash(list(get(el, 'labels')).map(visibleText).join(' '));
        if (named) return named;
        const title = textFrom(el, 'title');
        if (tagOf(el) === 'img') return squash(textFrom(el, 'alt') || title) || null;
        if (buttonText(el) !== null) return squash(buttonText(el) || title) || null;
        const fallback = squash(textFrom(el, 'placeholder')) || squash(title) || null;
        if (['textfield', 'combobox', 'iframe', 'slider', 'file'].includes(role)) return fallback;
        return visibleText(el) || fallback;
      };

      const valueOf = (el, role) => {
        const tag = tagOf(el);
        if (tag === 'select') return squash(list(get(el, 'selectedOptions')).map((option) => textFrom(option, 'text')).join(', '));
        if (role === 'checkbox' || role === 'radio') {
          return (tag === 'input' ? get(el, 'checked') : attribute(el, 'aria-checked') === 'true') ? '1' : '0';
        }
        if (tag === 'input') return ['button', 'file'].includes(role) ? null : textFrom(el, 'value');
        if (tag === 'textarea') return textFrom(el, 'value');
        return role === 'textfield' && get(el, 'isContentEditable') ? editedText(el) : null;
      };

      // The text of an editing host, read node by node so that a masked part stays out.
      const editedText = (host) => {
        let text = '';
        const visit = (node) => {
          if (isText(node)) text += textFrom(node, 'data');
          else if (isElement(node) && !hides(node)) for (const child of list(get(node, 'childNodes'))) visit(child);
        };
        visit(host);
        return text.replace(/\u00a0/g, ' ');
      };

      const describe = (el) => {
        const role = roleOf(el);
        if (!role) return null;
        return { el, role, label: nameOf(el, role), value: hides(el) ? null : valueOf(el, role), secure: isClosed(el) };
      };

      // MARK: Description of a part of the page

      // Lists elements and runs of text in document order. `secure` counts secure fields, `opaque`
      // says that a visible frame could not be read, `truncated` that the page is too large.
      const scan = (root, withFrames = false) => {
        const found = { items: [], secure: 0, opaque: false, truncated: false };
        let nodes = 0, run = null;
        const flush = () => {
          const label = run && squash(run.text);
          if (label) found.items.push({ el: run.el, role: 'text', label, value: null, secure: false });
          run = null;
        };
        const visit = (node, box, shown, spoken) => {
          if (++nodes > MAX_NODES) { found.truncated = true; return; }
          if (isText(node)) {
            if (shown && !spoken) { run ??= { el: box, text: '' }; run.text += textFrom(node, 'data'); }
            return;
          }
          if (!isElement(node) || SKIPPED.has(tagOf(node))) return;
          const style = styleOf(node);
          followInside(node);
          if (style.display === 'none') return;
          const inline = style.display.startsWith('inline') || style.display === 'contents';
          if (!inline) flush();
          const item = describe(node);
          if (item) { flush(); found.items.push(item); }
          if (hides(node)) { found.secure += 1; flush(); return; }
          if (isFrame(node)) {
            const inner = frameDocument(node), start = inner && get(inner, 'documentElement');
            const area = call(node, 'getBoundingClientRect');
            if (start && withFrames) visit(start, start, true, false);
            else if (!inner && area.width > 1 && area.height > 1) found.opaque = true;
            flush();
            return;
          }
          if (['textarea', 'select'].includes(tagOf(node))) { flush(); return; }
          if (item && item.role === 'textfield') { flush(); return; }
          const own = item && item.label !== null && !has(node, 'aria-label') && !has(node, 'aria-labelledby');
          for (const child of childrenOf(node)) {
            visit(child, inline ? box : node, style.visibility === 'visible', spoken || own);
          }
          if (!inline || item) flush();
        };
        visit(root, root, true, false);
        flush();
        return found;
      };

      // MARK: References

      // A reference stands for one element with one role, label and visible text. It expires when
      // any of them changes, so an agent or a person never approves one thing and gets another.
      const tokens = new Map(), latest = new WeakMap();
      let issued = 0;
      const printOf = (item) => JSON.stringify([item.role, item.label, item.role === 'text' ? '' : visibleText(item.el)]);
      const tokenFor = (item) => {
        const print = printOf(item);
        const recent = latest.get(item.el)?.find((token) => tokens.get(token)?.print === print);
        if (recent) return recent;
        const token = `${nonce}-${++issued}`;
        tokens.set(token, { ref: new WeakRef(item.el), role: item.role, print });
        latest.set(item.el, [...(latest.get(item.el) || []).slice(-7), token]);
        if (tokens.size > MAX_TOKENS) tokens.delete(tokens.keys().next().value);
        return token;
      };
      const elementOf = (token) => {
        const el = tokens.get(token)?.ref.deref();
        return el && get(el, 'isConnected') && get(el, 'ownerDocument') === document ? el : null;
      };
      // The element and every open shadow root inside of it.
      const withRoots = (node) => [node, ...[...(isElement(node) ? [node] : []), ...list(call(node, 'querySelectorAll', '*'))]
        .map((el) => get(el, 'shadowRoot')).filter(Boolean).flatMap(withRoots)];
      // Every node at which a click on the element can set off a script, for the element, its labels and
      // its form. The element and its labels come first, because a click can also land inside of them.
      const pathOf = (token) => {
        const el = elementOf(token);
        if (!el) return { nodes: [], own: 0, deep: 0, events: [] };
        const own = withRoots(el), deep = [...own, ...list(get(el, 'labels')).flatMap(withRoots)], form = formOf(el);
        // What the pointer is over can be drawn inside of the element without being a part of it, as in a slot.
        const over = aimed && reachOf(aimed).includes(el) ? aimed : null;
        // A click also focuses, and it changes or sends what is made for that.
        const changes = ['input', 'select'].includes(tagOf(el)) && !TEXT_INPUTS.has(get(el, 'type'));
        return {
          nodes: [...new Set([...deep, ...reachOf(...deep, form, over)])], own: own.length, deep: deep.length,
          events: ['click', 'mousedown', 'mouseup', 'pointerdown', 'pointerup', 'touchstart', 'touchend', 'focus', 'focusin',
            ...(changes ? ['input', 'change'] : []), ...(form ? ['submit', 'reset'] : []),
            ...(tagOf(el) === 'summary' ? ['toggle'] : [])],
        };
      };
      const itemOf = (el) => describe(el) || { el, role: 'text', label: visibleText(el) || null, value: null, secure: isClosed(el) };
      const resolve = (token) => {
        const el = elementOf(token), entry = tokens.get(token);
        if (!el) return null;
        const items = entry.role === 'text' ? [itemOf(el), ...scan(el).items.filter((item) => item.el === el)] : [itemOf(el)];
        return items.find((item) => printOf(item) === entry.print) || null;
      };

      const deepActive = () => {
        let el = get(document, 'activeElement');
        for (let root = el && get(el, 'shadowRoot'); root && get(root, 'activeElement'); root = get(el, 'shadowRoot')) {
          el = get(root, 'activeElement');
        }
        return el;
      };
      const isBody = (el) => el === get(document, 'body');
      const nodeAt = (x, y) => {
        let el = call(document, 'elementFromPoint', x, y);
        for (let root = el && get(el, 'shadowRoot'); root; root = get(el, 'shadowRoot')) {
          const inner = call(root, 'elementFromPoint', x, y);
          if (!inner || inner === el) break;
          el = inner;
        }
        return el;
      };
      const isLink = (el) => ['a', 'area'].includes(tagOf(el)) && (has(el, 'href') || has(el, 'xlink:href'));
      // Whether the element does something by itself when it is clicked.
      const actsItself = (el) => (tagOf(el) === 'input' ? get(el, 'type') !== 'hidden'
        : ['button', 'summary', 'textarea', 'select'].includes(tagOf(el)) || isLink(el) || isEditingHost(el));
      // Everything that a click on these nodes reaches: the nodes, all that is around them, and the same for
      // the control of every label on the way. A label leaves its control alone when the click met one of these
      // inside of it.
      const reachOf = (...starts) => {
        const reached = new Set(), free = new Set();
        const walk = (start) => {
          let isMet = false;
          for (let node = start; node && !(isMet ? reached : free).has(node); node = parentOf(node)) {
            reached.add(node);
            if (!isElement(node)) continue;
            isMet ||= isLink(node) || ['button', 'select', 'textarea'].includes(tagOf(node))
              || (tagOf(node) === 'input' && get(node, 'type') !== 'hidden');
            if (isMet) continue;
            free.add(node);
            if (tagOf(node) === 'label') walk(get(node, 'control'));
          }
        };
        starts.forEach(walk);
        return [...reached];
      };
      // Elements that can have a shadow root. A closed one cannot be seen from here: with a slot in it, a press
      // on a child of its host goes through it, past anything that waits there. Only the browser can tell.
      const HOSTS = new Set(['article', 'aside', 'blockquote', 'body', 'div', 'footer', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
        'header', 'main', 'nav', 'p', 'section', 'span']);
      const hostsFrom = (node) => reachOf(node).filter((at) => isElement(at) && !get(at, 'shadowRoot')
        && (HOSTS.has(tagOf(at)) || tagOf(at).includes('-')));
      const actingAt = (node) => reachOf(node).filter((at) => isElement(at) && actsItself(at));
      // The one place that decides what a press on a node sets off. `acting` are all controls on its way that do
      // something by themselves. Which of several the browser picks is not predicted: all of them count.
      const hitOf = (node) => {
        const frame = !isFrame(node) ? 'none' : frameDocument(node) ? 'sameSite' : 'crossOrigin';
        if (frame !== 'none') return { node, acting: [], control: node, frame };
        const acting = actingAt(node);
        let named = node;
        while (named && !(isElement(named) && roleOf(named))) named = parentOf(named);
        return { node, acting, control: acting[0] ?? named ?? null, frame };
      };
      const strike = (x, y) => {
        const node = nodeAt(x, y);
        return node ? hitOf(node) : null;
      };
      // Turning the wheel and dropping set no control off.
      const sets = (use) => use === 'press' || use === 'type';
      // Whether what is hit there is `el`, alone or, for a press, as one of several. A drop also counts for the very
      // element under the pointer.
      const belongsTo = (el, hit, use) => {
        if (use === 'wheel') return contains(el, hit.node);
        if (sets(use) && hit.acting.length > 1) return use === 'press' && hit.acting.includes(el);
        return hit.control === el || (hit.control === null && contains(el, hit.node)) || (use === 'drop' && hit.node === el);
      };
      // The other controls that a press on `el` sets off, or null when a person could not be told of all of them:
      // each needs a name, and a question has room for three.
      const othersOf = (acting, el) => {
        if (acting.length < 2) return [];
        const items = acting.map(itemOf), isNamed = (item) => squash(item.label || '') || visibleText(item.el);
        if (!acting.includes(el) || acting.length > 3 || !items.every(isNamed)) return null;
        return items.filter((item) => item.el !== el);
      };
      const isEditable = (el) => !get(el, 'disabled') && !get(el, 'readOnly') && (get(el, 'isContentEditable')
        || tagOf(el) === 'textarea' || (tagOf(el) === 'input' && TEXT_INPUTS.has(get(el, 'type'))));
      const hostOf = (el) => {
        let host = el;
        while (get(host, 'isContentEditable') && !isEditingHost(host)) host = get(host, 'parentElement');
        return host;
      };

      // MARK: Where to act

      const spotsOf = (el) => {
        const width = innerWidth, height = innerHeight, spots = [];
        for (const rect of list(call(el, 'getClientRects'))) {
          const left = Math.max(rect.left, 0), right = Math.min(rect.right, width);
          const top = Math.max(rect.top, 0), bottom = Math.min(rect.bottom, height);
          if (right - left < 1 || bottom - top < 1) continue;
          for (const [fx, fy] of [[0.5, 0.5], [0.2, 0.2], [0.8, 0.8], [0.8, 0.2], [0.2, 0.8]]) {
            spots.push([left + (right - left) * fx, top + (bottom - top) * fy]);
          }
          if (spots.length >= 25) break;
        }
        return spots;
      };
      // The browser is asked about the same point in whole pixels of the document.
      const settle = (x, y) => [Math.round(x + scrollX) - scrollX, Math.round(y + scrollY) - scrollY];
      const recordOf = (item) => {
        const { x, y, width, height } = call(item.el, 'getBoundingClientRect');
        return {
          token: tokenFor(item), role: item.role, label: clip(item.label, MAX_LABEL), value: clip(item.value, MAX_VALUE),
          secure: item.secure, x, y, width, height,
        };
      };
      const other = (hit) => {
        const others = !hit ? [] : hit.acting.length > 1 ? hit.acting : [hit.control ?? hit.node];
        return { problem: 'other', others: others.map((el) => recordOf(itemOf(el))) };
      };

      let aimed = null, aimedHosts = [], hosts = [];
      // The elements between what the pointer is over and the target.
      const innerNodes = (el) => {
        const path = [];
        for (let node = aimed; node && node !== el; node = parentOf(node)) path.push(node);
        return contains(el, aimed) ? path : [];
      };
      // `spec` has a token, or x and y in viewport coordinates, or both: the target and where to meet it.
      // `use` is press, drop or wheel. `judged` is what `signals` describes for the same target.
      const aim = ({ token, x, y }, use) => {
        const named = token === undefined ? null : resolve(token);
        if (token !== undefined && !named) return { problem: 'stale' };
        let spots = x === undefined ? spotsOf(named.el) : [[x, y]];
        if (!spots.length) return { problem: 'offscreen' };
        spots = spots.map(([left, top]) => settle(left, top));
        const fits = (at) => {
          const hit = strike(...at);
          return hit && (named ? belongsTo(named.el, hit, use) : use !== 'type' || hit.acting.length < 2);
        };
        // Beside the button in a card the link acts alone.
        const spot = spots.find((at) => fits(at) && strike(...at).acting.length < 2) || spots.find(fits);
        if (!spot) return other(strike(...spots[0]));
        const hit = strike(...spot), judged = named || itemOf(hit.control ?? hit.node);
        const item = named || (use === 'drop' ? itemOf(hit.node) : judged);
        const others = use === 'press' ? othersOf(hit.acting, judged.el) : [];
        if (!others) return other(hit);
        aimed = hit.node;
        hosts = aimedHosts = sets(use) ? hostsFrom(aimed) : [];
        // What is inside a frame is not seen here. There, the browser tells whether a drag begins.
        let draggable = hit.frame !== 'none';
        for (let node = hit.node; node && !draggable; node = parentOf(node)) draggable = get(node, 'draggable') === true;
        return {
          token: tokenFor(item), judged: tokenFor(judged), also: others.map(tokenFor), x: spot[0], y: spot[1],
          column: Math.round(spot[0] + scrollX), row: Math.round(spot[1] + scrollY), frame: hit.frame, draggable,
          secure: item.secure, hosts: hosts.length, inner: sets(use) && !actsItself(judged.el) ? innerNodes(judged.el).length : 0,
        };
      };

      // MARK: Conditions

      const composed = (text) => text.normalize('NFC');
      const judge = (condition) => {
        const root = condition.within === null ? get(document, 'documentElement') : elementOf(condition.within);
        if (!root) return 'gone';
        const found = scan(root, true);
        const readable = found.items.some((item) => !item.secure && item.value !== null);
        if (condition.within !== null && found.secure > 0 && !readable) return 'secure';
        const needle = composed(condition.text);
        const isPresent = found.items.some((item) => (item.label !== null && composed(item.label).includes(needle))
          || (item.value !== null && composed(item.value).includes(needle)));
        if (condition.present) return isPresent ? 'holds' : found.truncated ? 'unknown' : 'fails';
        // A page that is still loading does not show yet what it will hold.
        const isWhole = !found.truncated && !found.opaque && get(document, 'readyState') === 'complete';
        return isPresent ? 'fails' : isWhole ? 'holds' : 'unknown';
      };

      // MARK: Around the target

      const DIALOGS = 'dialog, [role=dialog], [role=alertdialog]';
      const LISTED = 'li, tr, article, [role=row], [role=listitem], [role=option], [role=treeitem], [role=article]';
      // These say themselves that what they show goes on without anyone acting.
      const MOVING = 'progress, [role=progressbar], [role=timer], [role=marquee], [role=status], [role=log], '
        + '[aria-live=polite], [aria-live=assertive]';
      const JOINED = new Set(['b', 'i', 'em', 'strong', 'mark', 'u']);
      const around = (el, selector) => {
        for (let at = parentOf(el); at; at = parentOf(at)) if (isElement(at) && call(at, 'matches', selector)) return at;
        return null;
      };
      // Many pages build a list without saying so. Then the same control with the same name is there again, in a
      // part of the same kind beside the one that holds `el`. That part, `el` itself if it stands beside the other
      // one without a part of its own, or null. Undefined when there is too much to compare.
      // A list ends with one item. What was once seen as an item stays one, and so does the same control in the
      // same kind of part of the same list, when the page draws it anew.
      const itemsSeen = new WeakSet(), listsSeen = new WeakMap();
      const repeatedPart = (el) => {
        const role = roleOf(el), name = role && nameOf(el, role), path = [];
        if (!role) return null;
        for (let at = el; at; at = parentOf(at)) {
          path.push(at);
          if (isElement(at) && call(at, 'matches', DIALOGS)) break;
        }
        const kindOf = (part, shared) => JSON.stringify([tagOf(part), isPage(shared) ? attribute(part, 'class') : null, role, name]);
        const twins = [];
        let asked = 0;
        const known = path.findIndex((shared, level) => level > 0 && isElement(path[level - 1])
          && ((level > 1 && itemsSeen.has(path[level - 1])) || listsSeen.get(shared)?.has(kindOf(path[level - 1], shared))));
        let closest = known > 0 ? known : path.length;
        for (const other of [...followed].flatMap((root) => list(call(root, 'querySelectorAll', tagOf(el))))) {
          if (contains(el, other) || contains(other, el)) continue;
          if (++asked > MAX_ELEMENTS) return undefined;
          if (roleOf(other) !== role || nameOf(other, role) !== name || !get(call(other, 'getClientRects'), 'length')) continue;
          let part = null, shared = other;
          for (; shared && !path.includes(shared); shared = parentOf(shared)) part = shared;
          const level = path.indexOf(shared), own = path[level - 1];
          if (level < 1 || level > closest || !isElement(own) || !isElement(part) || tagOf(own) !== tagOf(part)) continue;
          // The parts of a whole page, such as its root and what lies over it, are alike only by accident.
          const kind = attribute(own, 'class');
          if (own !== el && isPage(shared) && (!kind || kind !== attribute(part, 'class'))) continue;
          closest = level;
          twins.push({ level, own, part, shared });
        }
        for (const { level, own, part, shared } of twins) {
          if (level !== closest) continue;
          if (own !== el) { itemsSeen.add(own); itemsSeen.add(part); }
          if (!listsSeen.has(shared)) listsSeen.set(shared, new Set());
          listsSeen.get(shared).add(kindOf(own, shared));
        }
        return closest < path.length ? path[closest - 1] : null;
      };
      // Every text in `scope` outside of `el`, nearest to it first. Names of other controls say nothing about the
      // item. Of a frame only its title counts. Null when there is too much to read.
      const textsAround = (el, scope) => {
        const found = [], path = [];
        for (let at = el; at && at !== scope; at = parentOf(at)) path.push(at);
        let nodes = 0, length = 0, run = '', owner = scope;
        const add = (text, at) => {
          const shown = squash(text);
          if (shown) found.push({ text: shown, rank: [...path, scope].findIndex((outer) => contains(outer, at)) });
          length += shown.length;
        };
        const flush = () => { add(run, owner); run = ''; };
        const visit = (node, shown) => {
          if (++nodes > MAX_NODES / 10) return;
          if (isText(node)) { if (shown) run += textFrom(node, 'data'); return; }
          if (!isElement(node) || node === el || SKIPPED.has(tagOf(node))) return;
          const style = styleOf(node);
          if (style.display === 'none' || hides(node) || call(node, 'matches', MOVING)) return;
          const tag = tagOf(node), isShown = style.visibility === 'visible', before = owner;
          if (!JOINED.has(tag)) { flush(); owner = node; }
          if (isFrame(node)) add(textFrom(node, 'title'), node);
          else if (tag === 'img') add(textFrom(node, 'alt'), node);
          else if (['textfield', 'combobox'].includes(roleOf(node))) add(valueOf(node, roleOf(node)) || '', node);
          else if (roleOf(node) !== 'button' && tag !== 'input') {
            add(textFrom(node, 'aria-label'), node);
            for (const child of childrenOf(node)) visit(child, isShown);
          }
          if (!JOINED.has(tag)) { flush(); owner = before; }
        };
        visit(scope, true);
        flush();
        return nodes > MAX_NODES / 10 || length > 20000 ? null : found.sort((a, b) => a.rank - b.rank).map(({ text }) => text);
      };
      // Whether the element belongs to an item of a list, and the texts that tell what it is about: those of the
      // item, or else of the dialog or form around it.
      const surroundingsOf = (el) => {
        const item = around(el, LISTED) || repeatedPart(el);
        if (item === undefined || item === el) return { inItem: 'unknown', texts: null };
        if (item) return { inItem: 'yes', texts: textsAround(el, item) };
        const scope = around(el, DIALOGS + ', form, fieldset, details');
        const isOwn = scope && (call(scope, 'matches', DIALOGS) || !wrapsPage(scope));
        return { inItem: 'no', texts: isOwn ? textsAround(el, scope) : [] };
      };

      // Whether the element stands in something that lies over the page and that the page cannot merely claim: an
      // open dialog element or the top layer. A role proves nothing, and neither does a dialog around most of
      // the page.
      const standsInDialog = (el) => {
        for (let at = parentOf(el); at; at = parentOf(at)) {
          if (isElement(at) && call(at, 'matches', 'dialog[open], :modal, :popover-open') && !wrapsPage(at)) return true;
        }
        return false;
      };
      const aroundOf = (el) => ({ ...surroundingsOf(el), inDialogOrBar: standsInDialog(el) ? 'yes' : 'no' });

      // MARK: Waiting for changes

      const waiting = new Map();
      // Runs `check` after changes, at most every 100 ms, and answers its first result.
      const until = (id, check) => new Promise((answer) => {
        const options = { subtree: true, childList: true, attributes: true, characterData: true };
        const events = ['input', 'change', 'focusin', 'scroll', 'hashchange', 'popstate', 'transitionend', 'load'];
        let last = -Infinity, timer = null;
        const observer = new MutationObserver(() => soon());
        const finish = (result) => {
          observer.disconnect();
          clearTimeout(timer);
          for (const name of events) removeEventListener(name, soon, true);
          waiting.delete(id);
          answer(result);
        };
        const run = () => {
          timer = null;
          last = performance.now();
          const result = check();
          if (result) return finish(result);
          for (const root of followed) observer.observe(root, options);
        };
        const soon = () => {
          if (timer !== null) return;
          const wait = 100 - (performance.now() - last);
          if (wait <= 0) run(); else timer = setTimeout(run, wait);
        };
        waiting.set(id, () => finish(null));
        observer.observe(document, options);
        for (const name of events) addEventListener(name, soon, true);
        run();
      });

      // MARK: Proof

      const digest = (root) => JSON.stringify(scan(root).items.map((item) => [item.role, item.label, item.value]));
      // Whether the element is the page or a wrapper around most of it. A change in there can be anyone's.
      const isPage = (el) => ['html', 'body'].includes(tagOf(el));
      const wrapsPage = (el) => {
        if (isPage(el)) return true;
        let left = Infinity, top = Infinity, right = -Infinity, bottom = -Infinity;
        for (const part of [el, ...list(call(el, 'querySelectorAll', '*'))]) {
          const area = call(part, 'getBoundingClientRect');
          if (area.width < 1 || area.height < 1) continue;
          left = Math.min(left, area.left); right = Math.max(right, area.right);
          top = Math.min(top, area.top); bottom = Math.max(bottom, area.bottom);
          if ((right - left) * (bottom - top) > innerWidth * innerHeight / 2) return true;
        }
        return false;
      };
      // The part of the page that belongs to the element: the closest item, row, form or dialog around it. Many
      // elements have none.
      const ITEMS = 'li, tr, form, fieldset, dialog, article, details, [role=row], [role=listitem], [role=option], [role=group], '
        + '[role=treeitem], [role=dialog], [role=alertdialog], [role=form], [role=article]';
      const containerOf = (el) => {
        const parent = get(el, 'parentElement');
        const container = parent && call(parent, 'closest', ITEMS);
        return container && !wrapsPage(container) ? container : null;
      };
      // Which dialogs and menus are open.
      const OVERLAYS = 'dialog, [popover], [role=dialog], [role=alertdialog], [role=menu], [role=listbox], [aria-modal=true]';
      const numbers = new WeakMap();
      let numbered = 0;
      const overlays = () => [...followed].flatMap((root) => list(call(root, 'querySelectorAll', OVERLAYS))).filter((el) => {
        const area = call(el, 'getBoundingClientRect');
        return area.width > 1 && area.height > 1 && styleOf(el).visibility === 'visible';
      }).map((el) => {
        if (!numbers.has(el)) numbers.set(el, ++numbered);
        return numbers.get(el);
      }).join(' ');
      const stateOf = (el) => {
        const secure = hides(el);
        const aria = ['aria-expanded', 'aria-pressed', 'aria-selected', 'aria-checked', 'aria-current', 'aria-disabled'];
        return JSON.stringify([
          get(el, 'isConnected'), secure ? null : get(el, 'checked'), get(el, 'disabled'), get(el, 'open'),
          aria.map((name) => attribute(el, name)),
          secure ? null : valueOf(el, roleOf(el)), secure ? null : visibleText(el),
          isEditable(el) && contains(el, deepActive()),
        ]);
      };
      const caretOf = (el) => {
        if (!el || hides(el)) return '';
        try { return JSON.stringify([get(el, 'selectionStart'), get(el, 'selectionEnd')]); } catch { return ''; }
      };

      let armed = null;
      const seen = (kind) => (event) => {
        if (armed?.kind === kind && event.isTrusted) armed.hit = event.composedPath()[0];
      };
      for (const kind of ['click', 'keydown', 'drop', 'mousemove', 'wheel']) {
        addEventListener(kind, seen(kind), { capture: true, passive: true });
      }
      const baseline = (el, condition) => {
        const isWide = el !== null && !actsItself(el) && wrapsPage(el);
        // Escape without a focus and a click on an empty place have no target. Only a condition proves them.
        const hasTarget = el !== null && !isPage(el) && !(isWide && !roleOf(el));
        const container = hasTarget ? containerOf(el) : null;
        return {
          hasTarget, owns: hasTarget && !isWide,
          element: el && stateOf(el), content: el && digest(el), container, around: container && digest(container),
          overlays: overlays(), active: deepActive(), caret: caretOf(el), condition: condition && judge(condition),
        };
      };
      // Remembers how things are before the action. `kind` is the event that must arrive.
      const arm = (token, kind, condition) => {
        const el = token === null ? deepActive() : elementOf(token);
        if (token !== null && !el) return { problem: 'stale' };
        const before = baseline(el, condition);
        if (before.condition === 'gone') return { problem: 'stale' };
        armed = { el, kind, condition, before, hit: null, moves: {} };
        return {};
      };
      // Called right before the event that matters. What changed since `arm` changes by itself, or
      // by the pointer moving there, so it can prove nothing later.
      // A `token` must still be what it was, and be what the pointer reaches at `x`, `y`. `judged` is the
      // element that an approval may have been given for.
      const confirm = (token, x, y, use, judged) => {
        const answer = {}, about = judged ? elementOf(judged) : null;
        if (about) answer.around = aroundOf(about);
        if (token !== null) {
          const item = resolve(token), hit = strike(x, y);
          if (!item) return { problem: 'stale' };
          if (!hit || !belongsTo(item.el, hit, use)) return other(hit);
          answer.frame = hit.frame;
          const others = use === 'press' && about ? othersOf(hit.acting, about) : [];
          if (!others) return other(hit);
          answer.also = others.map(tokenFor);
          answer.alsoAround = others.map((other) => aroundOf(other.el));
          const now = sets(use) ? hostsFrom(hit.node) : [];
          answer.moved = hit.node !== aimed || now.length !== aimedHosts.length || now.some((at, index) => at !== aimedHosts[index]);
        }
        if (!armed) return answer;
        const now = baseline(armed.el, armed.condition);
        if (now.condition === 'gone') return { problem: 'stale' };
        answer.condition = now.condition;
        const before = armed.before;
        armed.moves = {
          element: now.element !== before.element || now.content !== before.content,
          around: now.container !== before.container || now.around !== before.around, overlays: now.overlays !== before.overlays,
        };
        armed.before = now;
        armed.hit = null;
        return answer;
      };
      const received = (el, node, kind) => {
        if (kind === 'keydown') return true;
        return belongsTo(el, hitOf(node), kind === 'drop' ? 'drop' : 'press');
      };
      // With a condition only the condition proves. Without one it takes a change of the target, of what
      // belongs to it, or a dialog or menu that opened or closed; a change elsewhere may be anyone's.
      const proof = () => {
        const { el, kind, condition, before, hit, moves } = armed;
        const arrived = hit !== null && received(el, hit, kind);
        const now = condition && judge(condition);
        const report = (by) => ({ by, arrived, elsewhere: hit !== null && !arrived, condition: now, before: before.condition });
        if (now === 'gone') return report('gone');
        if (condition) return report(now === 'holds' && before.condition === 'fails' ? 'expect' : null);
        if (!arrived || !before.hasTarget) return report(null);
        if (kind === 'drop') {
          return report(before.owns && !moves.element && get(el, 'isConnected') && digest(el) !== before.content ? 'dropTarget' : null);
        }
        if (before.owns && !moves.element && stateOf(el) !== before.element) return report('element');
        if (kind === 'keydown' && (deepActive() !== before.active || caretOf(el) !== before.caret)) return report('focus');
        if (!moves.overlays && overlays() !== before.overlays) return report('overlay');
        const { container } = before;
        if (container && !moves.around && get(container, 'isConnected') && digest(container) !== before.around) return report('container');
        return report(null);
      };

      // MARK: Text

      let expected = null;
      const plain = (text) => composed(text.replace(/\r\n?/g, '\n').replace(/\u00a0/g, ' '));
      // What is in the field now, to be compared here and never told.
      const held = (el) => get(el, 'isContentEditable') ? editedText(el) : get(el, 'value');
      // Whether text can go to the focused element, and what it must hold afterwards.
      const prepareText = (token, text) => {
        const active = deepActive();
        if (!active || isBody(active)) return { problem: 'unfocused' };
        if (isFrame(active)) return { problem: 'frame' };
        const el = hostOf(active);
        if (token !== null && resolve(token)?.el !== el) return { problem: 'unfocused' };
        if (isClosed(el) || isClosed(active)) return { problem: 'secure' };
        if (!isEditable(el)) return { problem: 'notEditable' };
        let before = null, after = null;
        if (get(el, 'isContentEditable')) {
          const selection = getSelection();
          if (selection.rangeCount && contains(el, selection.getRangeAt(0).commonAncestorContainer)) {
            const range = selection.getRangeAt(0), part = call(document, 'createRange');
            part.selectNodeContents(el);
            part.setEnd(range.startContainer, range.startOffset);
            before = part.toString();
            part.selectNodeContents(el);
            part.setStart(range.endContainer, range.endOffset);
            after = part.toString();
          }
        } else if (get(el, 'value') === '') {
          before = after = '';
        } else if (get(el, 'selectionStart') !== null) {
          before = get(el, 'value').slice(0, get(el, 'selectionStart'));
          after = get(el, 'value').slice(get(el, 'selectionEnd'));
        }
        expected = { el, text: before === null ? null : plain(before + text + after) };
        return {};
      };
      const textArrived = () => expected.text !== null && !isSecret(expected.el) && plain(held(expected.el)) === expected.text;

      // MARK: Scrolling

      let places = [];
      const placeOf = (el) => [el, get(el, 'scrollLeft'), get(el, 'scrollTop')];
      const armScroll = (x, y) => {
        armed = null;
        places = [];
        for (let node = nodeAt(x, y); node; node = parentOf(node)) if (isElement(node)) places.push(placeOf(node));
        const page = get(document, 'scrollingElement');
        if (page && !places.some(([node]) => node === page)) places.push(placeOf(page));
      };
      const scrolled = () => places.some(([el, left, top]) => get(el, 'scrollLeft') !== left || get(el, 'scrollTop') !== top);

      // MARK: Forms

      const formOf = (el) => get(el, 'form') || call(el, 'closest', 'form') || null;
      const isSubmit = (el) => (tagOf(el) === 'button' && get(el, 'type') === 'submit')
        || (tagOf(el) === 'input' && ['submit', 'image'].includes(get(el, 'type')));
      // The first submit button of the form is the one that Return presses.
      const defaultButtonOf = (form) => list(call(call(form, 'getRootNode'), 'querySelectorAll', 'button, input'))
        .find((el) => isSubmit(el) && get(el, 'form') === form) || null;
      // How the form is sent by `button`, whose own attributes come before those of the form. A script,
      // or a place that only this button sends to, can do anything.
      const methodOf = (form, button) => {
        const overrides = (name) => button !== null && has(button, name);
        const method = overrides('formmethod') ? get(button, 'formMethod') : get(form, 'method');
        if (method === 'post') return 'post';
        const action = overrides('formaction') ? get(button, 'formAction') : get(form, 'action');
        return overrides('formaction') || action.startsWith('javascript:') ? 'unknown' : 'get';
      };
      const describeForm = (form, el) => {
        const fields = list(get(form, 'elements')), button = defaultButtonOf(form);
        return {
          method: methodOf(form, isSubmit(el) ? el : button),
          asksPassword: fields.some(hides),
          asksPayment: fields.some((field) => /\bcc-/.test((attribute(field, 'autocomplete') || '').toLowerCase())),
          defaultLabel: button && clip(nameOf(button, 'button'), MAX_LABEL),
        };
      };

      return {
        observe() {
          const { items, truncated } = scan(get(document, 'documentElement'));
          const elements = [];
          let isCut = truncated;
          for (const item of items) {
            const rect = call(item.el, 'getBoundingClientRect');
            if (rect.width < 1 || rect.height < 1) continue;
            if (elements.length === MAX_ELEMENTS) { isCut = true; break; }
            elements.push(recordOf(item));
          }
          return { elements, truncated: isCut };
        },
        signals(token) {
          const item = resolve(token);
          if (!item) return { problem: 'stale' };
          const el = item.el, form = formOf(el);
          return {
            token: tokenFor(item), role: item.role, origin: roleAndOrigin(el)[1], label: clip(item.label, MAX_LABEL),
            text: clip(item.role === 'textfield' || item.secure ? null : visibleText(el) || null, MAX_LABEL),
            secure: item.secure, isDefault: form !== null && defaultButtonOf(form) === el, submits: isSubmit(el) && form !== null,
            form: form && describeForm(form, el), around: aroundOf(el),
          };
        },
        size: () => ({ width: innerWidth, height: innerHeight }),
        untold: () => untold.length,
        untoldNode: (index) => untold[index],
        told: (count) => { untold.splice(0, count); },
        remember: (el) => { everSecure.add(el); },
        element: (token) => elementOf(token),
        aimedNode: () => aimed,
        innerNode: (token, index) => innerNodes(elementOf(token))[index],
        innerRecord: (token, index) => recordOf(itemOf(innerNodes(elementOf(token))[index])),
        // The others for an element that the pointer cannot reach yet.
        others(token) {
          const el = elementOf(token), acting = el ? actingAt(el) : [], others = othersOf(acting, el);
          return others && (!acting.length || acting.includes(el)) ? others.map(tokenFor) : null;
        },
        hosts(token) {
          const el = elementOf(token);
          hosts = el ? hostsFrom(el) : [];
          return hosts.length;
        },
        hostNode: (index) => hosts[index],
        focused() {
          const active = deepActive();
          const isSomething = active && !isBody(active);
          hosts = isSomething ? hostsFrom(active) : [];
          return { token: isSomething ? tokenFor(itemOf(hostOf(active))) : null, isClear: !isSomething || actingAt(active).length < 2, hosts: hosts.length };
        },
        around(token) {
          const el = elementOf(token);
          return el ? aroundOf(el) : {};
        },
        path(token) {
          const { nodes, own, deep, events } = pathOf(token);
          return { count: nodes.length, own, deep, events };
        },
        pathNode: (token, index) => pathOf(token).nodes[index],
        focusProblem: (token, allowsNamedKeysOnly) => {
          const active = deepActive();
          if (token !== null && resolve(token)?.el !== (active && hostOf(active))) return { problem: 'moved' };
          if (token === null && active && !isBody(active)) return { problem: 'moved' };
          if (token !== null && actingAt(active).length > 1) return { problem: 'moved' };
          if (active && isFrame(active)) return { problem: 'frame' };
          return active && !allowsNamedKeysOnly && isClosed(active) ? { problem: 'secure' } : {};
        },
        aim, arm, confirm, proof, prepareText, textArrived, armScroll, scrolled, judge,
        untilProof: (id) => until(id, () => { const report = proof(); return report.by && report; }),
        untilText: (id) => until(id, () => textArrived()),
        untilScrolled: (id) => until(id, () => scrolled()),
        untilHolds: (id, condition) => until(id, () => {
          const result = judge(condition);
          return result === 'holds' || result === 'gone' ? result : null;
        }),
        cancel: (id) => { waiting.get(id)?.(); },
      };
    }
    """#
}
