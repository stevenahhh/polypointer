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
      const SKIPPED = new Set(['script', 'style', 'noscript', 'template', 'head', 'meta', 'link', 'svg:script', 'svg:style']);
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
      // Only an element of HTML does what its name says. One of SVG or MathML can bear the same name, as in
      // <math><input>, so it goes by another one here.
      const SPACES = { 'http://www.w3.org/1999/xhtml': '', 'http://www.w3.org/2000/svg': 'svg:' };
      const tagOf = (el) => (SPACES[get(el, 'namespaceURI')] ?? 'other:') + get(el, 'localName');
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
      // What is a password field now or is drawn like one. No text may go in.
      const isMasked = (el) => {
        const hint = (attribute(el, 'autocomplete') || '').toLowerCase();
        const secret = isPassword(el) || /\b(current|new)-password\b/.test(hint) || masks(styleOf(el));
        if (secret) keepSecret(el);
        return secret;
      };
      const hides = (el) => everSecure.has(el) || isMasked(el);
      // The words that say what a field may hold. Outside, they only make somebody be asked before text goes in, so a
      // false hit costs little: values are never told anyway.
      const wordsOf = (el) => {
        if (!isEditable(el)) return null;
        const parent = get(el, 'parentElement'), beside = parent && !isPage(parent) ? visibleText(parent) : '';
        return [...['id', 'name', 'placeholder', 'title', 'autocomplete'].map((name) => attribute(el, name) || ''),
          nameOf(el, roleOf(el)) || '', beside.length < 80 ? beside : ''].join(' | ');
      };

      // The one way by which text of the page leaves this reader, for labels, conditions and signals alike: the text
      // of a node, what a button shows, or the words of an attribute. What a secret field holds comes out nowhere,
      // whatever the field is by now. If the page itself copies it into a label, a clone or any other element, that
      // is not recognised.
      const textFrom = (node, name) => {
        if (!['data', 'value', 'text'].includes(name)) return attribute(node, name) || '';
        for (let at = isElement(node) ? node : parentOf(node); at; at = parentOf(at)) if (isElement(at) && everSecure.has(at)) return '';
        const closest = isElement(node) ? node : parentOf(node);
        // Nor what a field held that is a button by now, or the text that a text area began with.
        if (wereFields.has(closest) || (closest !== node && tagOf(closest) === 'textarea')) return '';
        return closest && isElement(closest) && hides(closest) ? '' : get(node, name) || '';
      };
      // The value of a field that came from the agent as a whole. Every other value stays here: outside, a field has a
      // value or none. The number of its changes is enough to compare it.
      const typed = new WeakMap(), versions = new WeakMap(), wereFields = new WeakSet();
      const versionOf = (el) => {
        const now = JSON.stringify([get(el, 'value'), get(el, 'checked'), get(el, 'selectedIndex')]), last = versions.get(el);
        if (last?.now !== now) versions.set(el, { now, count: (last?.count ?? 0) + 1 });
        return versions.get(el).count;
      };
      const isTextField = (el) => tagOf(el) === 'textarea' || (tagOf(el) === 'input' && TEXT_INPUTS.has(get(el, 'type')));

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
      const visibleText = (root) => shownIn(root).text;
      // The same, and whether all of it could be read: not a part that is secret, in a frame or too long.
      // Elements can lie in each other by the hundred, and each of them shows what is inside. So every part is read once
      // for one answer, during which the page cannot change.
      let shownParts = new Map();
      const partOf = (node) => {
        if (!isElement(node) || SKIPPED.has(tagOf(node))) return { text: '', isWhole: true };
        const known = shownParts.get(node);
        if (known) return known;
        const style = styleOf(node), button = buttonText(node), part = { text: '', isWhole: true };
        if (style.display === 'none') part.text = '';
        else if (isFrame(node) || hides(node)) part.isWhole = false;
        else if (button !== null) part.text = ' ' + button + ' ';
        else if (tagOf(node) === 'img') part.text = ' ' + textFrom(node, 'alt') + ' ';
        else if (!['input', 'textarea', 'select'].includes(tagOf(node))) {
          const space = !style.display.startsWith('inline') && style.display !== 'contents' ? ' ' : '';
          part.text = space;
          for (const child of childrenOf(node)) {
            if (part.text.length > 20000) { part.isWhole = false; break; }
            const inner = isText(child) ? { text: style.visibility === 'visible' ? get(child, 'data') : '', isWhole: true } : partOf(child);
            part.text += inner.text;
            part.isWhole &&= inner.isWhole;
          }
          part.text += space;
        }
        shownParts.set(node, part);
        return part;
      };
      const shownIn = (root) => {
        for (let at = parentOf(root); at; at = parentOf(at)) if (isElement(at) && everSecure.has(at)) return { text: '', isWhole: false };
        const { text, isWhole } = partOf(root);
        return { text: squash(text), isWhole };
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
        if (isTextField(el)) return !hides(el) && typed.has(el) && typed.get(el) === get(el, 'value') ? typed.get(el) : null;
        if (tag === 'input') return ['button', 'file'].includes(role) ? null : textFrom(el, 'value');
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
        if (isTextField(el)) wereFields.add(el);
        return { el, role, label: nameOf(el, role), value: hides(el) ? null : valueOf(el, role), secure: isMasked(el), filled: isTextField(el) && get(el, 'value') !== '' };
      };

      // MARK: Description of a part of the page

      // Lists elements and runs of text in document order. `hidden` counts fields whose value is not told, `opaque`
      // says that a visible frame could not be read, `truncated` that the page is too large.
      const scan = (root, withFrames = false) => {
        const found = { items: [], hidden: 0, opaque: false, truncated: false };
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
          if (hides(node) || (item?.filled && item.value === null)) found.hidden += 1;
          if (hides(node)) { flush(); return; }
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
      const itemOf = (el) => describe(el) || { el, role: 'text', label: visibleText(el) || null, value: null, secure: isMasked(el), filled: false };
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
      // MARK: What a press reaches

      const isLink = (el) => call(el, 'matches', ':any-link');
      const isField = (el) => ['textarea', 'select'].includes(tagOf(el)) || (tagOf(el) === 'input' && get(el, 'type') !== 'hidden');
      // Whether the browser itself does something when the element is clicked.
      const acts = (el) => ['button', 'summary', 'label'].includes(tagOf(el)) || isField(el) || isLink(el) || isEditingHost(el);
      const wayFrom = (node) => {
        const way = [];
        for (let at = node; at; at = parentOf(at)) if (isElement(at)) way.push(at);
        return way;
      };
      const hitOf = (node) => {
        const frame = !isFrame(node) ? 'none' : frameDocument(node) ? 'sameSite' : 'crossOrigin', way = wayFrom(node);
        return { node, frame, control: frame === 'none' ? way.find(acts) ?? way.find(roleOf) ?? null : node };
      };
      const strike = (x, y) => {
        const node = nodeAt(x, y);
        return node ? hitOf(node) : null;
      };
      // Whether what is hit there is `el` and nothing else. A drop also counts for the very element under the
      // pointer.
      const belongsTo = (el, hit, use) => {
        if (use === 'wheel') return contains(el, hit.node);
        return hit.control === el || (hit.control === null && contains(el, hit.node)) || (use === 'drop' && hit.node === el);
      };

      // MARK: Proof of a press

      // A press goes out without a question only when this proves which control it reaches, that the control is a
      // plain button or link which stands alone, and that a person sees the very words that are judged. It never
      // proves what a script of the control does. Whatever is not listed here is not proven, and a person is asked.
      const PLAIN = new Set(['span', 'b', 'i', 'em', 'strong', 'small', 'br', 'div', 'p', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'bdi', 'abbr', 'code', 'kbd']);
      const isPlain = (el) => PLAIN.has(tagOf(el)) && ['', 'none', 'presentation'].includes(attribute(el, 'role') || '') && !has(el, 'tabindex') && !get(el, 'shadowRoot')
        && !get(el, 'isContentEditable');
      // A picture beside the words takes no part in a press on the words.
      const isPicture = (el) => ['img', 'picture', 'source'].includes(tagOf(el))
        || (tagOf(el).startsWith('svg:') && !['svg:a', 'svg:foreignObject'].includes(tagOf(el)));
      const insideOf = (el) => list(call(el, 'querySelectorAll', '*'));
      // The runs of text in the element that a person can see, each with its place.
      const wordsIn = (el) => {
        const found = [];
        // What is left of the element for its text after every box in between has cut its part away.
        const areaFor = (parent) => {
          let { left, top, right, bottom } = call(el, 'getBoundingClientRect');
          for (let at = parent; ; at = parentOf(at)) {
            const style = styleOf(at);
            if (style.clipPath !== 'none' || style.clip !== 'auto') return null;
            if (style.overflowX !== 'visible' || style.overflowY !== 'visible') {
              const box = call(at, 'getBoundingClientRect');
              [left, top, right, bottom] = [Math.max(left, box.left), Math.max(top, box.top), Math.min(right, box.right), Math.min(bottom, box.bottom)];
            }
            if (at === el) return right - left > 1 && bottom - top > 1 ? { left, top, right, bottom } : null;
          }
        };
        const visit = (node) => {
          if (isElement(node)) {
            if (!['script', 'style', 'svg:script', 'svg:style', 'svg:title', 'svg:desc'].includes(tagOf(node))) {
              list(get(node, 'childNodes')).forEach(visit);
            }
            return;
          }
          if (!isText(node) || !get(node, 'data').trim()) return;
          const parent = get(node, 'parentElement'), style = styleOf(parent);
          if (!call(parent, 'checkVisibility', { opacityProperty: true, visibilityProperty: true })
            || /(?:^rgba\(.*,|\/)\s*0(?:\.0+)?%?\)$/.test(style.webkitTextFillColor)) return;
          const range = call(document, 'createRange'), area = areaFor(parent);
          range.selectNodeContents(node);
          const rect = area && list(range.getClientRects()).find(({ width, height, x, y }) => width > 1 && height > 1
            && x + width / 2 >= area.left && x + width / 2 <= area.right && y + height / 2 >= area.top && y + height / 2 <= area.bottom);
          if (rect) found.push({ text: get(node, 'data'), spot: [rect.x + rect.width / 2, rect.y + rect.height / 2] });
        };
        visit(el);
        return found;
      };
      // Letters that are no text of the page: a pseudo element or the mark of a list item. An empty one shows nothing.
      const drawsLetters = (el) => ['::before', '::after'].some((part) => {
        const { content } = get(document, 'defaultView').getComputedStyle(el, part);
        return !['none', 'normal', '""'].includes(content);
      }) || (styleOf(el).display.includes('list-item') && styleOf(el).listStyleType !== 'none');
      const bare = (text) => text.normalize('NFC').toLowerCase().replace(/\s+/g, '');
      // A link that only opens its address, here or in a new window.
      const goesSomewhere = (target) => {
        const base = call(document, 'querySelector', 'base[target]');
        return !['', '_self', '_blank'].includes((target || (base && get(base, 'target')) || '').toLowerCase());
      };
      const onlyOpens = (link) => ['http:', 'https:'].includes(get(link, 'protocol')) && !has(link, 'download') && get(link, 'ping') === ''
        && !goesSomewhere(get(link, 'target'));
      // The only kind of link that one answer of the person covers: it opens an address of this site and stands in no dialog or form.
      const isPlainLink = (el) => tagOf(el) === 'a' && isLink(el) && !has(el, 'role') && onlyOpens(el) && get(el, 'origin') === location.origin
        && leadsSomewhere(el) && !around(el, NAMED);
      // Whether the link opens another address, or a part of this page that is there. One that leads nowhere is how pages
      // write a button for a script.
      const leadsSomewhere = (link) => {
        const [address, part] = get(link, 'href').split('#');
        if (address !== location.href.split('#')[0]) return true;
        try { return Boolean(part && call(document, 'getElementById', decodeURIComponent(part))); } catch { return false; }
      };
      // Why a press on `node`, which belongs to the control `el`, is not proven, or null. A key goes to what has the
      // focus, and what is around a field hears it as well. Only a label does not.
      const unprovenOf = (el, node, isKey) => {
        if (isEditable(el)) {
          const isAlone = !isKey || (deepActive() === el && !wayFrom(parentOf(el)).some((at) => acts(at) && tagOf(at) !== 'label'));
          return isAlone ? null : 'otherFocus';
        }
        if (!acts(el)) return isKey ? 'otherFocus' : 'otherParts';
        const isButton = tagOf(el) === 'button';
        // A reset button empties its form without any script.
        if (isButton ? get(el, 'type') === 'reset' : !(tagOf(el) === 'a' && isLink(el))) return 'otherParts';
        const way = wayFrom(node ?? el), inside = insideOf(el);
        const around = way.slice(way.indexOf(el) + 1);
        const over = way.slice(0, way.indexOf(el)).filter((at) => !isPlain(at));
        if (over.length && over.every(isPicture)) return 'notReadable';
        if (call(el, 'getRootNode') !== document || over.length || around.some((at) => acts(at) || get(at, 'shadowRoot') || tagOf(at).includes(':'))
          || inside.length > 200 || inside.some((at) => !isPlain(at) && !isPicture(at))
          || list(get(el, 'labels')).length || get(el, 'popoverTargetElement') || get(el, 'commandForElement')) return 'otherParts';
        if (!isButton && !onlyOpens(el)) return 'otherAddress';
        const words = bare(wordsIn(el).map(({ text }) => text).join(''));
        // A name may say more than the words: both are rated.
        if (!words || !bare(nameOf(el, roleOf(el)) || '').includes(words) || [el, ...inside].some(drawsLetters)) return 'notReadable';
        return null;
      };
      // Elements that can have a shadow root. A closed one cannot be seen from here, and something can wait in it.
      // Only the browser can tell, and it is asked about each of these.
      const HOSTS = new Set(['article', 'aside', 'blockquote', 'body', 'div', 'footer', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
        'header', 'main', 'nav', 'p', 'section', 'span']);
      const canHost = (el) => HOSTS.has(tagOf(el)) || tagOf(el).includes('-');
      const hostsFor = (el) => (acts(el) && !isField(el) ? [...wayFrom(el), ...insideOf(el)] : []).filter(canHost);

      const isEditable = (el) => !get(el, 'disabled') && !get(el, 'readOnly') && (get(el, 'isContentEditable')
        || tagOf(el) === 'textarea' || (tagOf(el) === 'input' && TEXT_INPUTS.has(get(el, 'type'))));
      const hostOf = (el) => {
        let host = el;
        while (get(host, 'isContentEditable') && !isEditingHost(host)) host = get(host, 'parentElement');
        return host;
      };

      // MARK: Where to act

      // The words come first: beside them a picture can lie, or another control.
      const spotsOf = (el) => {
        const width = innerWidth, height = innerHeight;
        const spots = wordsIn(el).map(({ spot }) => spot).filter(([x, y]) => x >= 0 && y >= 0 && x < width && y < height).slice(0, 10);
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
      const recordOf = (item) => {
        const { x, y, width, height } = call(item.el, 'getBoundingClientRect');
        return {
          token: tokenFor(item), role: item.role, label: clip(item.label, MAX_LABEL), value: clip(item.value, MAX_VALUE),
          secure: item.secure, filled: item.filled === true, x, y, width, height,
        };
      };
      const other = (hit) => ({ problem: 'other', others: hit ? [recordOf(itemOf(hit.control ?? hit.node))] : [] });

      let aimed = null, hosts = [];
      // `spec` has a token, or x and y in viewport coordinates: the target. `use` is press, drop or wheel. `judged` is
      // what `signals` describes for the same target.
      const aim = ({ token, x, y }, use) => {
        const named = token === undefined ? null : resolve(token);
        if (token !== undefined && !named) return { problem: 'stale' };
        const first = named ? null : strike(x, y), control = named ? named.el : first?.control;
        const spots = named ? spotsOf(named.el) : [[x, y], ...(use === 'press' && control ? spotsOf(control) : [])];
        if (!spots.length) return { problem: 'offscreen' };
        const fits = spots.map((at) => ({ at, hit: strike(...at) }))
          .filter(({ hit }) => hit && (named ? belongsTo(named.el, hit, use) : control ? hit.control === control : hit.node === first.node));
        if (!fits.length) return other(strike(...spots[0]));
        const { at: spot, hit } = (use === 'press' && fits.find(({ hit }) => hit.control && !unprovenOf(hit.control, hit.node))) || fits[0];
        const judged = named || itemOf(hit.control ?? hit.node), item = named || (use === 'drop' ? itemOf(hit.node) : judged);
        aimed = hit.node;
        hosts = use === 'press' ? hostsFor(judged.el) : [];
        // What is inside a frame is not seen here. There, the browser tells whether a drag begins.
        let draggable = hit.frame !== 'none';
        for (let node = hit.node; node && !draggable; node = parentOf(node)) draggable = get(node, 'draggable') === true;
        return {
          token: tokenFor(item), judged: tokenFor(judged), x: spot[0], y: spot[1], frame: hit.frame, draggable, secure: item.secure,
          hosts: hosts.length, column: spot[0] + scrollX, row: spot[1] + scrollY,
          isProven: use === 'press' && !isField(judged.el) && unprovenOf(judged.el, hit.node) === null,
        };
      };

      // MARK: Conditions

      const composed = (text) => text.normalize('NFC');
      const judge = (condition) => {
        const root = condition.within === null ? get(document, 'documentElement') : elementOf(condition.within);
        if (!root) return 'gone';
        const found = scan(root, true);
        const needle = composed(condition.text);
        const isPresent = found.items.some((item) => (item.label !== null && composed(item.label).includes(needle))
          || (item.value !== null && composed(item.value).includes(needle)));
        // The value of a field is not told, so nobody can wait for it in there.
        if (!isPresent && condition.within !== null && found.hidden > 0) return 'secure';
        if (condition.present) return isPresent ? 'holds' : found.truncated ? 'unknown' : 'fails';
        // A page that is still loading does not show yet what it will hold.
        const isWhole = !found.truncated && !found.opaque && get(document, 'readyState') === 'complete';
        return isPresent ? 'fails' : isWhole ? 'holds' : 'unknown';
      };

      // MARK: Around the target

      const DIALOGS = 'dialog, [role=dialog], [role=alertdialog]';
      // Besides an item of a list, this is what an element belongs to.
      const NAMED = DIALOGS + ', form, fieldset, details, [role=form]';
      const LISTED = 'li, tr, article, [role=row], [role=listitem], [role=option], [role=treeitem], [role=article]';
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
      const itemsSeen = new WeakSet(), listsSeen = new WeakMap(), MAX_ALIKE = 10000;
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
        for (const other of [...followed].flatMap((root) => list(call(root, 'querySelectorAll', get(el, 'localName'))))) {
          if (contains(el, other) || contains(other, el)) continue;
          if (++asked > MAX_ALIKE) return undefined;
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
      // Controls whose value a person reads beside their name.
      const isValued = (el) => isTextField(el) || tagOf(el) === 'select' || (tagOf(el) === 'input' && get(el, 'type') === 'range');
      // Whether all of the text that names the element could be read. Otherwise it can say that the value is secret.
      const isNameWhole = (el) => [...(attribute(el, 'aria-labelledby') || '').split(/\s+/).filter(Boolean)
        .map((id) => call(document, 'getElementById', id)), ...list(get(el, 'labels'))].every((label) => !label || shownIn(label).isWhole);
      // What the prompt says of a field. `before` is the text in front of one that has no name.
      const fieldFor = (el, before) => {
        const own = nameOf(el, roleOf(el)), label = own || before, secret = hides(el) || !isNameWhole(el), parent = get(el, 'parentElement');
        const words = [...['id', 'name', 'autocomplete'].map((name) => attribute(el, name) || ''), label, own || !parent || isPage(parent) ? '' : visibleText(parent)];
        return { label, secret, words: words.join(' | '), isChoice: !isTextField(el),
          value: secret ? '' : tagOf(el) === 'select' ? valueOf(el, 'combobox') : get(el, 'value') };
      };
      // Everything that a person reads in `scope` outside of `el`, nearest to it first. `texts` tell what it is about, and
      // a field is one of them, with its name and value; `first` is the one that stands first in the page;
      // the names of other controls do not, and stand in `rest`. `states` counts the changes of every field, box and
      // list. Null when there is too much to read, or a frame that shows something and cannot be read.
      let beside = new Set();
      const textsAround = (el, scope, budget) => {
        const found = [], states = [], levels = new Map(), fields = new Set();
        for (let at = el; at && at !== scope; at = parentOf(at)) levels.set(at, levels.size);
        let unsaid = 0, length = 0, run = '', rank = levels.size, inControl = false, isWhole = true, inLabel = false, owner = null, isUnread = false, pictures = 0;
        const add = (text) => {
          const shown = squash(text);
          if (shown && !inLabel) found.push({ text: shown, inControl, rank, owner });
          length += shown.length;
        };
        const flush = () => { add(run); run = ''; };
        const drawn = (node, part) => {
          const { content, display } = get(get(node, 'ownerDocument'), 'defaultView').getComputedStyle(node, part);
          const words = content.match(/^(?:"(?:[^"\\]|\\.)*"\s*)+(?=$|\/)/);
          if (words) run += [...words[0].matchAll(/"((?:[^"\\]|\\.)*)"/g)].map(([, text]) => text).join('');
          else if (display !== 'none' && !/^(?:|none|normal|(?:no-)?(?:open|close)-quote)$/.test(content)) {
            // A picture, or something that the style makes up, such as a number that counts.
            if (/^(?:url|image-set|[a-z-]*gradient)\(/.test(content)) pictures += 1; else isUnread = true;
          }
        };
        const visit = (node, shown) => {
          if (--budget.nodes < 0) return;
          if (isText(node)) { if (shown) run += textFrom(node, 'data'); return; }
          if (!isElement(node) || node === el || SKIPPED.has(tagOf(node))) return;
          const style = styleOf(node), tag = tagOf(node), role = roleOf(node);
          if (style.display === 'none') return;
          if (isField(node)) states.push(versionOf(node));
          if (isField(node) && get(node, 'type') === 'radio' && get(node, 'checked')) unsaid += 1;
          if (isValued(node)) {
            flush();
            fields.add(node);
            if (style.visibility !== 'visible') return;
            // Without a name of its own a field takes the text directly before it, which is then not told twice.
            const before = found.at(-1), isBefore = before && !before.field && before.owner === get(node, 'parentElement');
            const field = fieldFor(node, !nameOf(node, role) && isBefore ? found.pop().text : '');
            found.push({ text: field.label, field, inControl, rank });
            return;
          }
          // Masked text, which a person sees as dots.
          if (hides(node)) { if (squash(get(node, 'textContent') || '')) isUnread = true; return; }
          const isShown = style.visibility === 'visible', before = [rank, inControl, inLabel, owner], isJoined = JOINED.has(tag);
          if (!isJoined) { flush(); rank = levels.get(node) ?? rank; owner = node; }
          // The words of a label are told as the name of its field.
          const labelled = tag === 'label' && get(node, 'control');
          inLabel ||= Boolean(labelled) && isValued(labelled) && contains(scope, labelled);
          inControl ||= role === 'button';
          const inner = isFrame(node) && frameDocument(node), area = call(node, 'getBoundingClientRect');
          const isDrawn = isShown && area.width > 1 && area.height > 1;
          if (isFrame(node) && !inner && isDrawn) isWhole = false;
          if (canHost(node) && style.display !== 'none') beside.add(node);
          if (isDrawn && (tag === 'canvas' || (tag === 'img' && !textFrom(node, 'alt')))) pictures += 1;
          if (tag === 'img') add(textFrom(node, 'alt'));
          else if (buttonText(node) !== null) add(buttonText(node));
          else if (inner) visit(get(inner, 'documentElement'), true);
          else {
            add(textFrom(node, isFrame(node) ? 'title' : 'aria-label'));
            drawn(node, '::before');
            for (const child of childrenOf(node)) visit(child, isShown);
            drawn(node, '::after');
          }
          if (!isJoined) { flush(); [rank, inControl, inLabel, owner] = before; }
        };
        visit(scope, true);
        flush();
        if (!isWhole || budget.nodes < 0 || length > budget.length) return null;
        const told = (isRest) => found.filter((item) => item.inControl === isRest).sort((a, b) => a.rank - b.rank), texts = told(false);
        return { texts: texts.map(({ text, field }) => field ?? text), first: texts.indexOf(found.find((item) => !item.inControl && item.text)),
          rest: told(true).map(({ text }) => text).filter(Boolean), unsaid, fields, isUnread, pictures, states: states.join(' ') };
      };
      const says = ({ texts }) => texts.some((text) => text.label ?? text);
      // The fields of the rest of the page, or of the dialog: a button can stand in a group of its own. One without a
      // name, or in a list, is only counted. All of them are compared.
      const fieldsElsewhere = (el, near) => {
        const dialog = around(el, DIALOGS), far = [], states = [];
        let left = 0;
        for (const node of [...followed].flatMap((root) => list(call(root, 'querySelectorAll', 'input, textarea, select')))) {
          if (node === el || near.has(node) || !isValued(node) || (dialog && !contains(dialog, node))
            || styleOf(node).visibility !== 'visible' || !get(call(node, 'getClientRects'), 'length')) continue;
          const field = states.length < MAX_ELEMENTS && !around(node, LISTED) ? fieldFor(node, '') : null;
          states.push(field?.label, versionOf(node));
          if (field?.label) far.push(field); else left += 1;
        }
        return { far, left, states: JSON.stringify(states) };
      };
      // Whether the element belongs to an item of a list, and what tells what it is about: the texts of the item, or of
      // the dialog or form around it, or of the smallest part of the page around it that shows any other text.
      const NOTHING = { texts: [], rest: [], states: '' }, UNKNOWN = { texts: null, rest: [], states: '' };
      const textsNear = (el) => {
        beside = new Set();
        // For all levels together: each one is read anew. An item is read once, and it can be a whole article.
        const budget = { nodes: MAX_NODES / 5, length: 20000 }, whole = { nodes: MAX_NODES, length: 200000 };
        const item = around(el, LISTED) || repeatedPart(el);
        if (item === undefined || item === el) return { inItem: 'unknown', ...UNKNOWN };
        if (item) {
          let found = textsAround(el, item, whole);
          // What tells the item can be in the part that cannot be read, so it is not the same as an item without texts.
          if (found?.isUnread) return { inItem: 'yes', ...UNKNOWN };
          // Alone in its item, the control names the item. What stands beside the item is about something else, so it is
          // only counted. A box or field without a name is something that nobody can be told about.
          if (found && !says(found) && !found.rest.length) {
            const list = found.states === '' && isElement(parentOf(item)) ? textsAround(el, parentOf(item), whole) : null;
            found = list && { ...found, unsaid: found.pictures + list.texts.length + list.rest.length };
          }
          return { inItem: 'yes', ...(found ?? UNKNOWN) };
        }
        const named = around(el, NAMED);
        const first = named && (call(named, 'matches', DIALOGS) || !wrapsPage(named)) ? named : parentOf(el);
        // What a dialog or form holds is kept, even when it shows no text. One that shows nothing at all can still
        // have its heading beside it.
        let kept = NOTHING;
        for (let at = first; at; at = parentOf(at)) {
          if (!isElement(at)) continue;
          if (at !== named && wrapsPage(at)) break;
          const found = textsAround(el, at, budget);
          if (!found) return { inItem: 'no', ...UNKNOWN };
          const isScope = at === named, isDialog = isScope && call(at, 'matches', DIALOGS);
          if (says(found) || isDialog || (isScope && found.rest.length)) return { inItem: 'no', ...found };
          if (isScope) kept = found;
        }
        // Then the person is told that there is more on the page, if there is.
        const isMore = visibleText(get(document, 'body')) !== visibleText(el);
        return { inItem: 'no', ...kept, unsaid: (kept.unsaid ?? 0) + (isMore ? 1 : 0) };
      };
      const surroundingsOf = (el) => {
        const { fields, isUnread, pictures, ...near } = textsNear(el);
        if (isUnread && near.texts) near.unsaid += 1;
        if (near.inItem !== 'no' || !near.texts) return near;
        const { far, left, states } = fieldsElsewhere(el, fields ?? new Set());
        return { ...near, far, unsaidFar: left, states: near.states + states };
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
          shownParts = new Map();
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

      // A change of a secret field proves nothing, or a guess could be checked against it.
      const changesOf = (el, value) => (hides(el) ? null : isField(el) ? versionOf(el) : value);
      const digest = (root) => JSON.stringify(scan(root).items.map((item) => [item.role, item.label, changesOf(item.el, item.value)]));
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
          changesOf(el, valueOf(el, roleOf(el))), secure ? null : visibleText(el),
          isEditable(el) && contains(el, deepActive()),
        ]);
      };
      const caretOf = (el) => {
        if (!el || hides(el)) return '';
        try { return JSON.stringify([get(el, 'selectionStart'), get(el, 'selectionEnd')]); } catch { return ''; }
      };

      let armed = null;
      const seen = (kind) => (event) => {
        if (armed?.kind === kind && event.isTrusted) armed.hit ??= event.composedPath()[0];
      };
      for (const kind of ['click', 'keydown', 'drop', 'mousemove', 'wheel']) {
        addEventListener(kind, seen(kind), { capture: true, passive: true });
      }
      const baseline = (el, condition) => {
        const isWide = el !== null && !acts(el) && wrapsPage(el);
        // Escape without a focus and a click on an empty place have no target. Only a condition proves them.
        const hasTarget = el !== null && !isPage(el) && !(isWide && !roleOf(el));
        const scope = hasTarget ? around(el, LISTED + ', ' + NAMED) : null, container = scope && !wrapsPage(scope) ? scope : null;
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
      // Everything that a rating can rest on. `node` is what the pointer is over, if anything is.
      const factsOf = (item, node, isKey) => {
        const { el } = item, form = formOf(el), shown = shownIn(el);
        // What a field or a list of choices shows is its value, which is not told here.
        const isTold = shown.isWhole && !item.secure && !['textfield', 'combobox'].includes(item.role);
        const { inItem, ...near } = surroundingsOf(el);
        return {
          facts: {
            role: item.role, origin: roleAndOrigin(el)[1], label: clip(item.label, MAX_LABEL), text: isTold ? clip(shown.text, MAX_LABEL) : null,
            secure: item.secure, isDefault: form !== null && defaultButtonOf(form) === el, submits: isSubmit(el) && form !== null,
            form: form && describeForm(form, el), unproven: unprovenOf(el, node, isKey), inItem, inDialogOrBar: standsInDialog(el) ? 'yes' : 'no',
          },
          near,
        };
      };
      // What was told about an element, and where it leads.
      const told = new Map();
      const addressOf = (el) => {
        if (isLink(el)) return [get(el, 'href')?.baseVal ?? get(el, 'href'), ...['target', 'ping', 'download'].map((name) => attribute(el, name))].join(' ');
        const form = isSubmit(el) || isTextField(el) ? formOf(el) : null, button = form && (isSubmit(el) ? el : defaultButtonOf(form));
        return form && [...['action', 'method', 'target'].map((name) => get(form, name)),
          ...['formAction', 'formMethod', 'formTarget'].map((name) => button && get(button, name))].join(' ');
      };
      // What the address of a link says besides its host. One that cannot be read comes out as it is written.
      const linkAddressOf = (el) => {
        if (!isLink(el)) return null;
        const address = String(get(el, 'href')?.baseVal ?? get(el, 'href'));
        try { const { pathname, search, hash } = new URL(address, get(document, 'baseURI')); return pathname + search + hash; } catch { return address; }
      };
      // What a link and its parts say besides the text that shows. It is only rated, never shown.
      const linkTitleOf = (el) => (isLink(el) && squash([el, ...insideOf(el)]
        .flatMap((at) => ['title', 'aria-label', 'aria-description', 'alt'].map((name) => textFrom(at, name))).join(' '))) || null;
      const factPrint = (el, facts) => JSON.stringify([facts, addressOf(el), linkTitleOf(el)]);
      // Whether an element that a person or a rating knows is still what was told about it.
      const compared = (token, node, isKey = false) => {
        const item = token && resolve(token);
        if (!item) return token ? { same: false } : { same: true };
        const { facts, near } = factsOf(item, node, isKey);
        return { same: factPrint(item.el, facts) === told.get(token), inItem: facts.inItem, ...near };
      };
      // What changed since `arm` changes by itself, or by the pointer moving there, so it can prove nothing later.
      const steady = (answer) => {
        if (!armed) return answer;
        const now = baseline(armed.el, armed.condition), { before } = armed;
        if (now.condition === 'gone') return { problem: 'stale' };
        armed.moves = {
          element: now.element !== before.element || now.content !== before.content,
          around: now.container !== before.container || now.around !== before.around, overlays: now.overlays !== before.overlays,
        };
        armed.before = now;
        armed.hit = null;
        return { ...answer, condition: now.condition };
      };
      let pressedAddress = null;
      // How often the page was left. A browser can keep it and show it again without loading it.
      let left = 0;
      addEventListener('pagehide', () => { left += 1; }, true);
      // The last look, in one answer: `token` is still what it was and what the pointer reaches at `x`, `y`, and
      // `judged` is still what was told about it.
      const confirm = (token, x, y, use, judged) => {
        const item = resolve(token), hit = strike(x, y);
        if (!item) return { problem: 'stale' };
        if (!hit || !belongsTo(item.el, hit, use)) return other(hit);
        pressedAddress = addressOf(item.el);
        return steady({ frame: hit.frame, ...compared(judged, hit.node) });
      };
      // Between press and release. A click exists only when the button goes up, so until then nothing is lost: the
      // browser still holds `token` for the pressed element, it is still there, and its words and its address are the
      // same.
      const holds = (token, x, y) => {
        const item = resolve(token), hit = strike(x, y);
        return item !== null && hit !== null && call(item.el, 'matches', ':active') && belongsTo(item.el, hit, 'press')
          && addressOf(item.el) === pressedAddress;
      };
      // The same between down and up of Space. Only what the browser itself presses waits for the up; a field takes
      // the character at once, and so does a script.
      const holdsKey = (token) => {
        const el = elementOf(token), active = deepActive();
        if (el && (!acts(el) || isEditable(el))) return true;
        return resolve(token) !== null && Boolean(active) && el === hostOf(active) && addressOf(el) === pressedAddress;
      };
      // What a key goes to when nothing has the focus: this page. Null when something has it or a dialog lies over it.
      const unfocusedPage = () => {
        const active = deepActive();
        if ((active && !isBody(active)) || [...followed].some((root) => call(root, 'querySelector', ':modal'))) return null;
        return JSON.stringify([location.href, get(document, 'title')]);
      };
      // The last look before a key: the focus is still where it was.
      const confirmFocus = (token, isNamedKey, judged, before) => {
        if (before !== null && unfocusedPage() !== before) return { problem: 'changed' };
        const active = deepActive(), isSomething = active && !isBody(active);
        if (token === null ? isSomething : resolve(token)?.el !== (active && hostOf(active))) return { problem: 'stale' };
        if (active && isFrame(active)) return { problem: 'frame' };
        if (active && !isNamedKey && isMasked(active)) return { problem: 'secure' };
        pressedAddress = isSomething ? addressOf(hostOf(active)) : null;
        return steady(compared(judged, null, true));
      };
      const received = (el, node, kind) => {
        if (kind === 'keydown') return true;
        return belongsTo(el, hitOf(node), kind);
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
        if (isMasked(el) || isMasked(active)) return { problem: 'secure' };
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
        // Whether nothing stays in the field but what the agent typed.
        const isOwn = before + after === '' || (typed.has(el) && typed.get(el) === get(el, 'value'));
        expected = { el, isOwn, text: before === null ? null : plain(before + text + after) };
        return {};
      };
      const textArrived = () => {
        const { el, text, isOwn } = expected, isThere = text !== null && !hides(el) && plain(held(el)) === text;
        if (isThere && isOwn && isTextField(el)) typed.set(el, get(el, 'value'));
        return isThere;
      };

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
      // Whether sending the form does no more than following a link. A form that names no method or no address is
      // how pages write one that a script sends, so both must stand there, for the button too.
      const opensAddress = (form, button, fields) => {
        const isWritten = (el, name, value) => (attribute(el, name) || '').trim() !== '' && /^https?:/.test(value);
        const overrides = (name) => button !== null && has(button, name);
        return isWritten(form, 'action', get(form, 'action')) && get(form, 'method') === 'get'
          && (!overrides('formmethod') || get(button, 'formMethod') === 'get')
          && (!overrides('formaction') || isWritten(button, 'formaction', get(button, 'formAction')))
          && !goesSomewhere(overrides('formtarget') ? get(button, 'formTarget') : get(form, 'target'))
          && !fields.some((field) => hides(field) || get(field, 'type') === 'file' || isPayment(field));
      };
      const isPayment = (field) => /\bcc-/.test((attribute(field, 'autocomplete') || '').toLowerCase());
      const describeForm = (form, el) => {
        const fields = list(get(form, 'elements')), button = defaultButtonOf(form);
        return {
          opensAddress: opensAddress(form, isSubmit(el) ? el : button, fields),
          asksPassword: fields.some(hides),
          asksPayment: fields.some(isPayment),
          defaultLabel: button && clip(nameOf(button, 'button'), MAX_LABEL),
        };
      };

      const reader = {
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
        signals(token, isKey) {
          const item = resolve(token);
          if (!item) return { problem: 'stale' };
          const { facts, near } = factsOf(item, !isKey && aimed && contains(item.el, aimed) ? aimed : null, isKey);
          told.set(token, factPrint(item.el, facts));
          if (told.size > MAX_TOKENS) told.delete(told.keys().next().value);
          hosts = [...beside];
          return { ...facts, token, ...near, beside: hosts.length, words: wordsOf(item.el), wasSecret: everSecure.has(item.el),
            address: addressOf(item.el), isLink: isPlainLink(item.el), linkAddress: linkAddressOf(item.el), linkTitle: linkTitleOf(item.el), left,
            site: location.origin };
        },
        size: () => ({ width: innerWidth, height: innerHeight }),
        untold: () => untold.length,
        untoldNode: (index) => untold[index],
        told: (count) => { untold.splice(0, count); },
        remember: (el) => { everSecure.add(el); },
        element: (token) => elementOf(token),
        aimedNode: () => aimed,
        hosts(token) {
          const el = elementOf(token);
          hosts = el ? hostsFor(el) : [];
          return hosts.length;
        },
        hostNode: (index) => hosts[index],
        // Whether a click into the element only places the caret there, and whether it has the focus.
        isField(token) {
          const el = elementOf(token);
          return el !== null && isEditable(el);
        },
        hasFocus(token) {
          const active = deepActive();
          return Boolean(active) && elementOf(token) === hostOf(active);
        },
        focused() {
          const active = deepActive(), el = active && !isBody(active) ? hostOf(active) : null;
          // A field can be shown by a component whose button hears the key.
          hosts = !el ? [] : isField(el) ? wayFrom(el).filter(canHost) : hostsFor(el);
          return { token: el ? tokenFor(itemOf(el)) : null, hosts: hosts.length };
        },
        around(token) {
          const el = elementOf(token);
          return el ? surroundingsOf(el) : {};
        },
        aim, arm, unfocusedPage, confirm, confirmFocus, holds, holdsKey, proof, prepareText, textArrived, armScroll, scrolled, judge,
        untilProof: (id) => until(id, () => { const report = proof(); return report.by && report; }),
        untilText: (id) => until(id, () => textArrived()),
        untilScrolled: (id) => until(id, () => scrolled()),
        untilHolds: (id, condition) => until(id, () => {
          const result = judge(condition);
          return result === 'holds' || result === 'gone' ? result : null;
        }),
        cancel: (id) => { waiting.get(id)?.(); },
      };
      // Every call is an answer of its own.
      return Object.fromEntries(Object.entries(reader).map(([name, method]) => [name, (...given) => {
        shownParts = new Map();
        return method(...given);
      }]));
    }
    """#
}
