/// What `PageDriver` runs in a page, in its private world.
enum PageScript {
    /// Defined once per document. `find` resolves a selector the way `ControlSelector` parsed
    /// it; `key` numbers elements for refs, per document. An error that starts with `later: `
    /// may be over in a moment (something in the way, a field still hidden): `PageDriver.js`
    /// tries again for a while before it reports it.
    ///
    /// The page can't reach this world, as long as this never runs the page's own functions:
    /// `caller` would give one the function it was called from, and with that, `V`. Strict
    /// functions have no `caller`, in case one is run all the same. `V` is kept under a symbol:
    /// any name on `window` may be an element's id.
    static let library = #"""
        const V = window[Symbol.for('vane-control')] ??= (() => {
          'use strict';
          const doc = Math.random().toString(36).slice(2) + performance.now().toString(36), keys = new WeakMap(), els = new Map();
          let next = 1;
          const key = el => { let k = keys.get(el); if (!k) { k = next++; keys.set(el, k); els.set(k, new WeakRef(el)); } return k; };
          const fail = message => { throw new Error(message); };
          const later = message => fail('later: ' + message);
          // XHTML keeps the source case in tagName; the checks below are uppercase.
          const tag = el => (el.localName || '').toUpperCase();
          // As people read it: any run of spaces, non-breaking ones too, is one; invisible characters are none.
          const squash = s => (s || '').replace(/[\u00ad\u200b\u2060\ufeff]/g, '').replace(/\s+/g, ' ').trim();
          // A cut is marked, so what is missing never passes for the end.
          const clean = (s, most = 120) => { s = squash(s); return s.length > most ? s.slice(0, most - 1).trimEnd() + '…' : s; };
          const parent = el => el.parentElement || el.getRootNode().host || null;
          // A form answers `form.title`, `form.children`, … with its field of that name, so what any
          // element may be asked goes by attribute or by selector.
          const children = el => el.localName === 'form' ? [...el.querySelectorAll(':scope > *')] : [...el.children];
          const titled = el => el.getAttribute('title');
          const inIt = (el, other) => Node.prototype.contains.call(el, other);
          const boxOf = el => el.localName === 'label' && el.control || el;
          const types = {checkbox: 'checkbox', radio: 'radio', button: 'button', submit: 'button', reset: 'button',
                         image: 'button', range: 'slider', search: 'searchbox', number: 'spinbutton', hidden: null, file: 'button'};
          const tags = {BUTTON: 'button', SELECT: 'combobox', TEXTAREA: 'textbox', IMG: 'img', NAV: 'navigation',
                        MAIN: 'main', FORM: 'form', UL: 'list', OL: 'list', LI: 'listitem', TABLE: 'table',
                        DIALOG: 'dialog', SUMMARY: 'button', OPTION: 'option', HEADER: 'banner', FOOTER: 'contentinfo'};
          const interactive = new Set(['link', 'button', 'textbox', 'searchbox', 'checkbox', 'radio', 'combobox', 'slider', 'switch', 'tab',
                                       'menuitem', 'menuitemcheckbox', 'menuitemradio', 'treeitem', 'option', 'listbox', 'spinbutton']);
          // These hold other things: their text is what is in them, not what they are called.
          const holders = new Set(['listbox', 'menu', 'menubar', 'tree', 'grid', 'treegrid', 'table', 'list', 'tablist', 'radiogroup', 'group',
                                   'toolbar', 'form', 'navigation', 'main', 'banner', 'contentinfo', 'complementary', 'region', 'search',
                                   'dialog', 'alertdialog', 'document', 'application', 'feed', 'article', 'rowgroup']);
          const boxes = new Set(['checkbox', 'radio', 'switch', 'menuitemcheckbox', 'menuitemradio']);
          const typed = new Set(['textbox', 'searchbox', 'combobox', 'spinbutton', 'slider']);
          const editable = el => el.isContentEditable && el.hasAttribute('contenteditable');
          const role = el => {
            const explicit = el.getAttribute('role');
            // Only a plain word: a page-written role could otherwise forge `[ref=eN]` lines.
            const token = (explicit || '').trim().split(/\s+/)[0].toLowerCase();
            if (/^[a-z]{1,32}$/.test(token) && !['none', 'presentation', 'generic'].includes(token)) return token;
            // Not a drawing's own <a>, whose address is not a plain string.
            if (el.localName === 'a' && typeof el.href === 'string') return el.hasAttribute('href') ? 'link' : null;
            if (el.localName === 'input') { const t = (el.type || 'text').toLowerCase(); return t in types ? types[t] : 'textbox'; }
            if (/^H[1-6]$/.test(tag(el))) return 'heading';
            if (editable(el)) return 'textbox';
            // A label people see instead of its box, which the page hides.
            if (el.localName === 'label') {
              const box = el.control, kind = box?.localName === 'input' && types[box.type];
              return ['checkbox', 'radio', 'button'].includes(kind) && !shown(box) ? kind : null;
            }
            return tags[tag(el)] || null;
          };
          // Text in `el` short of what is in `inner`, the controls listed on their own.
          const textBut = (el, inner) => {
            let out = '';
            const walk = node => {
              for (const child of node.childNodes) {
                if (child.nodeType === 3) out += child.data;
                else if (child instanceof Element && !inner.includes(child) && !['SCRIPT', 'STYLE'].includes(tag(child)) && shown(child)) {
                  const apart = getComputedStyle(child).display !== 'inline';
                  if (apart) out += ' ';
                  walk(child);
                  if (apart) out += ' ';
                }
              }
            };
            walk(el);
            return squash(out);
          };
          const labelled = el => {
            const label = clean(el.getAttribute('aria-label'));
            if (label) return label;
            const root = el.getRootNode(), by = el.getAttribute('aria-labelledby');
            return by ? clean(by.split(/\s+/).map(id => root.getElementById?.(id)?.textContent || '').join(' ')) : '';
          };
          // `el.labels[0]`, without going through the page for each of thousands of elements.
          let labels = null;
          const labelOf = el => {
            if (!labels) {
              labels = new Map();
              for (const label of deep('label')) if (label.control && !labels.has(label.control)) labels.set(label.control, label);
              queueMicrotask(() => labels = null);   // the page may change once this is done
            }
            return labels.get(el);
          };
          const name = (el, inner = []) => {
            const said = labelled(el);
            if (said) return said;
            const written = labelOf(el), label = written && clean(textBut(written, [el]));
            if (label) return label;
            if (el.localName === 'img') return clean(el.alt || el.title);
            if (el.localName === 'iframe') return clean(el.title || el.name);
            if (el.localName === 'input' && ['submit', 'button', 'reset'].includes(el.type)) return clean(el.value || el.title || {submit: 'Submit', reset: 'Reset'}[el.type]);
            if (['INPUT', 'TEXTAREA', 'SELECT'].includes(tag(el))) return clean(el.placeholder || el.alt || el.title);
            if (editable(el)) return clean(el.getAttribute('aria-placeholder') || el.dataset.placeholder || titled(el));
            const r = role(el);
            if (holders.has(r) || r === 'combobox') return clean(titled(el));
            const text = clean(inner.length ? textBut(el, inner) : el.innerText || el.textContent);
            if (text) return text;
            // Only a picture in it, which may have a name.
            for (const part of el.querySelectorAll('[aria-label], img[alt], [title]')) {
              const own = clean(part.getAttribute('aria-label') || part.getAttribute('alt') || titled(part));
              if (own) return own;
            }
            return clean(titled(el));
          };
          // What the page's author calls something it gives people no name for.
          const hint = el => {
            const parts = [el, ...el.querySelectorAll('i, svg, span, use, img')].slice(0, 8);
            const icon = parts.map(p => /(?:^|\s)(?:fa|bi|ti|mdi|icon|glyphicon|lucide|octicon)-([a-z][\w-]{1,40})/i.exec(p.getAttribute('class') || '')?.[1]
              || /#(?:icon-)?([\w-]{2,40})$/.exec(p.localName === 'use' && p.getAttribute('href') || '')?.[1]
              || /([^/?#]{2,40})\.\w{2,5}(?:[?#].*)?$/.exec(p.localName === 'img' && !/^data:/.test(p.getAttribute('src') || '') && p.getAttribute('src') || '')?.[1]);
            return clean([el.getAttribute('name'), el.getAttribute('data-testid'), ...icon, el.getAttribute('id'), el.localName === 'input' && !['text', 'checkbox', 'radio'].includes(el.type) && el.type]
              .find(s => s && /[a-z]{2}/i.test(s)) || '', 40);
          };
          // A password field's value is never read out.
          const secret = el => el.localName === 'input' && (el.type || '').toLowerCase() === 'password';
          // `checkVisibility` calls a `display: contents` wrapper hidden, having no box of its own,
          // though what is in it shows: it shows when whatever it sits in does.
          const contents = el => getComputedStyle(el).display === 'contents';
          const shown = el => {
            for (let at = el, slotted = false; at;) {
              if (!at.checkVisibility || at.checkVisibility({visibilityProperty: true})) return true;
              if (!contents(at) || getComputedStyle(at).visibility !== 'visible') return false;
              // What a slot holds itself shows only when nothing was put in it, and a
              // component's children only when it has a slot for them.
              if (!slotted && at.localName === 'slot' && at.assignedNodes().length) return false;
              if (!at.assignedSlot && at.parentElement?.shadowRoot) return false;
              // Nor does what a closed <details> or a skipped part of the page holds.
              const holder = at.parentElement;
              if (holder?.localName === 'details' && !holder.open && at.localName !== 'summary') return false;
              if (holder && getComputedStyle(holder).contentVisibility === 'hidden') return false;
              slotted = !!at.assignedSlot;
              at = at.assignedSlot || at.parentElement || at.getRootNode().host;
            }
            return false;
          };
          // What stands for an element on screen: itself, or for a wrapper with no box of its own
          // the first element, or range of text, drawn in it. Null when there is none.
          const inside = el => {
            const slotted = el.localName === 'slot' ? el.assignedNodes() : [];
            for (const node of slotted.length ? slotted : (el.shadowRoot || el).childNodes) {
              // `shown` leaves a filled slot out, as its own fallback isn't drawn; what fills it is.
              const open = node instanceof Element && (shown(node) || node.localName === 'slot' && node.assignedNodes().length
                && contents(node) && getComputedStyle(node).visibility === 'visible');
              let found = null;
              if (node.nodeType === 3 && node.data.trim()) { found = document.createRange(); found.selectNodeContents(node); }
              else if (open) found = contents(node) ? null : node;
              const b = found?.getBoundingClientRect();
              if (b?.width && b.height) return found;
              const deeper = open && inside(node);
              if (deeper) return deeper;
            }
            return null;
          };
          const drawn = el => !contents(el) ? el : shown(el) ? inside(el) : null;
          // Plain elements the page listens for clicks on: a handler of its own, a cell or row the
          // keyboard can reach, or the hand pointer starting here rather than round it.
          const clickable = (el, r = role(el)) => {
            if (['BODY', 'HTML', 'LABEL'].includes(tag(el)) || interactive.has(r)) return false;
            if (el.hasAttribute('onclick')) return true;
            if (el.hasAttribute('tabindex') && ['gridcell', 'row', 'cell', 'listitem', 'article', 'img'].includes(r)) return true;
            const around = parent(el);
            return getComputedStyle(el).cursor === 'pointer' && (!around || getComputedStyle(around).cursor !== 'pointer');
          };
          // Checkboxes and switches drawn from other elements say so with ARIA.
          // A label stands for its checkbox. Null when nothing says.
          const state = el => {
            const box = boxOf(el), aria = box.getAttribute('aria-checked');
            return box.localName === 'input' && ['checkbox', 'radio'].includes(box.type) ? box.checked : aria && aria === 'true';
          };
          const ticked = el => !!state(el);
          const disabled = el => el.localName !== 'form' && boxOf(el).matches(':disabled');
          const describe = (el, depth, {r = role(el), called = name(el), ref = interactive.has(r)} = {}) => {
            const out = {depth, role: r || 'text', name: called};
            if (ref) {
              out.key = key(el);
              const b = (drawn(el) || el).getBoundingClientRect();
              out.at = b.bottom < 0 ? -1 : b.top > innerHeight ? 1 : 0;
              if (!called && r !== 'link') out.hint = hint(el);
            }
            if (r === 'heading') out.level = Number(tag(el)[1]) || Number(el.getAttribute('aria-level')) || 0;
            if (secret(el)) out.filled = !!el.value;
            else if (['INPUT', 'TEXTAREA', 'SELECT'].includes(tag(el))) { if (typed.has(r)) out.value = clean(String(el.value)); }
            else if (editable(el) || r === 'combobox') { const text = clean(el.innerText); if (text !== called) out.value = text; }
            if (boxes.has(r)) out.checked = ticked(el);
            if (disabled(el) || el.getAttribute('aria-disabled') === 'true') out.disabled = true;
            if (el.getAttribute('aria-selected') === 'true') out.selected = true;
            if (['true', 'false'].includes(el.getAttribute('aria-expanded'))) out.expanded = el.getAttribute('aria-expanded') === 'true';
            if (r === 'link') out.url = el.href;
            if (r === 'iframe') out.url = el.src;
            return out;
          };
          // Which of several controls with one name each is: the heading, label or text of the
          // largest part of the page that holds only that one. A link has its address for it.
          const tellApart = (rows, end = Infinity) => {
            const groups = new Map();
            for (const row of rows) {
              if (!row.node.key || ['link', 'iframe'].includes(row.node.role)) continue;
              const id = row.node.role + ' ' + row.node.name + ' ' + (row.node.hint || '');
              groups.set(id, [...(groups.get(id) || []), row]);
            }
            for (const group of groups.values()) {
              if (group.length < 2) continue;
              group.forEach(({el, node}, i) => {
                if (performance.now() > end) return;
                const others = [group[i - 1]?.el, group[i + 1]?.el].filter(Boolean);
                let scope = el;
                for (let up = parent(el); up && !others.some(other => inIt(up, other)); up = parent(up)) scope = up;
                if (scope === el) return;
                const title = [...scope.querySelectorAll('h1, h2, h3, h4, h5, h6, [role=heading], legend, caption, th, strong, b')]
                  .find(t => !el.contains(t) && shown(t) && squash(t.textContent));
                const text = clean(labelled(scope) || title?.textContent || textBut(scope, [el]), 60);
                if (text && text !== node.name) node.in = text;
              });
            }
          };
          // `texts`: what the page says outside its controls, each with the element that says it.
          let texts = null;
          // `look` 'before' remembers the page's text; 'after' answers with what is new in it since.
          const snapshot = (root, onlyInteractive, maxDepth, look) => {
            const rows = [], end = performance.now() + 1500, said = look ? new Map() : null;
            let seen = 0, partial = false;
            const walk = (el, depth, within) => {
              if (partial || !(el instanceof Element)) return;
              // A page that takes seconds to read would hold up everything after this, the page itself too.
              if (++seen % 64 === 0 && performance.now() > end) { partial = true; return; }
              if (el.getAttribute('aria-hidden') === 'true' || !shown(el)) return;
              if (['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE'].includes(tag(el))) return;
              if (['IFRAME', 'FRAME'].includes(tag(el))) {
                // What is in a frame can't be read from here, but that there is one is said.
                const b = el.getBoundingClientRect();
                if (!within && b.width >= 20 && b.height >= 20) rows.push({el, depth, r: 'iframe', ref: true, called: name(el)});
                return;
              }
              const r = role(el), control = interactive.has(r), plain = !within && !control && clickable(el, r);
              const own = within || control ? '' : squash([...el.childNodes].filter(n => n.nodeType === 3).map(n => n.data).join(' '));
              if (said && own && !said.has(own)) said.set(own, el);
              const at = rows.length;
              let listed = true;
              if (control || plain) rows.push({el, depth, r: r || 'clickable', ref: true});
              else if (!within && !onlyInteractive && r) rows.push({el, depth, r, ref: false});
              else listed = false;
              if (!within && !onlyInteractive && own && (!r || holders.has(r) && !plain)) {
                rows.push({depth: depth + (listed ? 1 : 0), text: clean(own)});
                listed = true;
              }
              if (!maxDepth || depth < maxDepth) {
                // In a button, a heading or a short card only the controls are news: its name has the rest.
                const leaf = within || control && !holders.has(r) || r === 'heading' || r === 'img'
                  || plain && squash(el.textContent).length <= 120;
                for (const child of [...children(el), ...(el.shadowRoot?.children || [])]) walk(child, depth + (listed ? 1 : 0), leaf);
              }
              const row = rows[at];
              if (row?.el !== el || row.called !== undefined) return;
              const inner = rows.slice(at + 1).filter(other => other.ref).map(other => other.el);
              row.called = name(el, control || plain ? inner : []);
              // A box that is only the click area round one control, or round several, says nothing of its own.
              if (plain && inner.length && (!row.called || inner.length === 1 && row.called === name(inner[0]))) {
                rows.splice(at, 1);
                for (const other of rows.slice(at)) other.depth--;
              }
            };
            walk(root, 0, false);
            for (const row of rows) row.node = row.text === undefined ? describe(row.el, row.depth, row) : {depth: row.depth, role: 'text', name: row.text};
            tellApart(rows, end);
            const out = {doc, nodes: rows.map(row => row.node), partial};
            if (look === 'after' && texts && !partial) out.news = news(said, texts);
            if (look) texts = look === 'before' ? said : null;   // a snapshot beside an action leaves the action's alone
            return out;
          };
          // What is said now and wasn't before, by whole paragraphs.
          const news = (now, before) => {
            const out = [], told = new Set();
            for (const [text, el] of now) {
              if (before.has(text)) continue;
              let block = el;
              while (parent(block) && getComputedStyle(block).display === 'inline') block = parent(block);
              let up = block;
              while (up && !told.has(up)) up = up.parentNode;
              if (up) continue;
              told.add(block);
              const whole = squash(block.innerText);
              out.push(whole && whole.length <= 300 ? whole : clean(text, 300));
            }
            return out;
          };
          // The page and every open web component in it, as a snapshot lists them.
          const roots = (root = document) => [root, ...[...root.querySelectorAll('*')].flatMap(el => el.shadowRoot ? roots(el.shadowRoot) : [])];
          const deep = css => roots().flatMap(root => [...root.querySelectorAll(css)]);
          const nodes = path => {
            const found = document.evaluate(path, document, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
            return Array.from({length: found.snapshotLength}, (_, i) => found.snapshotItem(i)).filter(n => n instanceof Element);
          };
          // The control a piece of text belongs to, as a click on the text would use it.
          const control = el => {
            for (let at = el; at && at !== document.body; at = parent(at)) {
              const r = role(at);
              if (interactive.has(r) && !holders.has(r) || at.localName === 'label' || at.localName === 'summary') return at;
            }
            for (let at = el, up = 0; at && up < 6; at = parent(at), up++) if (clickable(at)) return at;
            return null;
          };
          // What `sel` may mean, the likeliest kind first: a control called exactly that, then
          // anything that says exactly that, then the same for a part of the text.
          const tiers = sel => {
            switch (sel.kind) {
              case 'css': {
                const found = [...document.querySelectorAll(sel.value)];
                return [found.length ? found : deep(sel.value)];
              }
              case 'xpath': return [nodes(sel.value)];
              case 'text': {
                const want = squash(sel.value).toLowerCase(), rank = new Map();
                const has = text => squash(text).toLowerCase().includes(want);
                const add = (el, text, other) => {
                  if (has(text)) rank.set(el, Math.min(rank.get(el) ?? 9, (squash(text).toLowerCase() === want ? 0 : 2) + other));
                };
                const visit = el => {
                  if (['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE'].includes(tag(el)) || !has(el.textContent)) return;
                  const inner = children(el).filter(child => has(child.textContent));
                  inner.forEach(visit);
                  if (inner.length && ![...el.childNodes].some(n => n.nodeType === 3 && has(n.data)) || !shown(el)) return;
                  const box = control(el);
                  if (!box) return add(el, el.textContent, 1);
                  add(box, name(box), 0);
                  if (!rank.has(box)) rank.set(box, 2);
                };
                for (const root of roots()) for (const el of root === document ? [document.body || document.documentElement] : root.children) visit(el);
                for (const el of deep('input[type=submit], input[type=button], input[type=reset], [aria-label], img[alt], [title]')) {
                  const box = shown(el) && control(el);
                  if (box) add(box, name(box), 0);
                }
                // As the page has them. Sorting by position takes WebKit seconds for a long list.
                const inOrder = deep('*').filter(el => rank.has(el));
                return [0, 1, 2, 3].map(at => inOrder.filter(el => rank.get(el) === at));
              }
              case 'role': {
                const want = squash(sel.name).toLowerCase();
                const found = deep('*').filter(el => (sel.value === 'clickable' ? clickable(el) : role(el) === sel.value) && shown(el)
                  && (!want || name(el).toLowerCase().includes(want)));
                return want ? [found.filter(el => name(el).toLowerCase() === want), found.filter(el => name(el).toLowerCase() !== want)] : [found];
              }
              case 'label': {
                const want = squash(sel.value).toLowerCase();
                return [deep('input,select,textarea,[contenteditable],[aria-label],[aria-labelledby]')
                  .filter(el => shown(el) && name(el).toLowerCase().includes(want))];
              }
              case 'ref': {
                if (sel.doc !== doc) fail('stale: the page has changed since that snapshot; run `vane browse snapshot` again');
                const el = els.get(sel.key)?.deref();
                if (!el || !el.isConnected) fail('stale: that element is gone; run `vane browse snapshot` again');
                return [[el]];
              }
            }
            fail('unknown selector');
          };
          const all = sel => tiers(sel).flat();
          // Without those that only hold another one of them.
          const innermost = found => {
            const among = new Set(found), outer = new Set();
            for (const el of found) for (let up = el.parentNode; up && !outer.has(up); up = up.parentNode) if (among.has(up)) outer.add(up);
            return found.filter(el => !outer.has(el));
          };
          const spelled = sel => sel.kind + '=' + sel.value + (sel.name ? '[name="' + sel.name + '"]' : '');
          // The one element a command means. Several that fit equally well are an error that lists
          // them, never a guess: the wrong "Delete" can't be taken back.
          const find = sel => {
            // `click Save`, `click "Sign in"`: words alone are CSS, for elements called that.
            const words = sel.kind === 'css' && /^[\p{L}\p{N}][\p{L}\p{N} '’-]*$/u.test(sel.value);
            let found = tiers(sel).find(tier => tier.length) || fail('no element matches ' + spelled(sel)
              + (words ? '; for the one that says so: text=' + sel.value : ''));
            if (['css', 'xpath', 'ref'].includes(sel.kind)) return found.find(shown) || found[0];
            found = innermost(found);
            if (found.length > 1) {
              const want = squash(sel.kind === 'text' ? sel.value : sel.name), same = found.filter(el => want && name(el) === want);
              if (same.length) found = same;
            }
            if (found.length === 1 || found[0].href && found.every(el => el.href === found[0].href)) return found[0];
            fail('ambiguous: ' + JSON.stringify({what: spelled(sel), ...list(found, 10)}));
          };
          const list = (found, most = 50) => {
            const rows = found.slice(0, most).map(el => ({el, node: describe(el, 0, {ref: true, r: role(el) || (clickable(el) ? 'clickable' : 'text')})}));
            tellApart(rows);
            return {doc, nodes: rows.map(row => row.node), total: found.length};
          };
          // Whether `a` is `b` or holds it, through web components.
          const holds = (a, b) => { for (let at = b; at; at = at.assignedSlot || parent(at)) if (at === a) return true; return false; };
          const under = (x, y) => {
            let hit = document.elementFromPoint(x, y);
            for (let deeper; hit?.shadowRoot && (deeper = hit.shadowRoot.elementFromPoint(x, y)) && deeper !== hit;) hit = deeper;
            return hit;
          };
          // A control inside `el` that a click at the point would press. Not a text field: that is what a
          // click on the box round one is for. Nor a component's own button that shows its words.
          const part = (el, x, y) => {
            const inner = holds(el, under(x, y)) && control(under(x, y));
            if (!inner || inner === el || inner === boxOf(el) || !holds(el, inner)) return null;
            const field = typed.has(role(inner)) && (inner.matches('textarea, input:not([type=range])') || editable(inner));
            return field || el.shadowRoot && inner.getRootNode() === el.shadowRoot && inner.querySelector('slot:not([name])') ? null : inner;
          };
          // Brings an element or a text into view. A text comes with what holds it, which can be taller than
          // the window or the pane it scrolls in; then those are scrolled to its first line.
          const bring = (target, block) => {
            const up = at => at.parentElement || at.getRootNode().host;
            let at = target instanceof Range ? up(target.startContainer) : target;
            while (at !== target && contents(at)) at = up(at);
            at.scrollIntoView({block, inline: 'center', behavior: 'instant'});
            if (at === target) return;
            const show = (pane, top, bottom) => {
              const line = target.getClientRects()[0], y = line && line.top + line.height / 2;
              if (y < top || y > bottom) pane.scrollBy({top: y - (top + bottom) / 2, behavior: 'instant'});
            };
            for (; at && at !== document.documentElement; at = up(at)) {
              const b = at.getBoundingClientRect();
              show(at, b.top, b.bottom);
              if (/fixed|absolute/.test(getComputedStyle(at).position)) break;   // a menu, which the list it is written in doesn't scroll
            }
            show(window, 0, innerHeight);
          };
          // The first words of `el` that are in no control in it and not only for a screen reader. Not a
          // sign, or an icon font's name for one: a × closes things.
          const words = el => {
            const texts = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
            for (let node; node = texts.nextNode();) {
              const around = node.parentElement, owner = /[\p{L}\p{N}]/u.test(node.data) && shown(around) && control(around);
              if (owner === false || owner && owner !== el && holds(el, owner) || /^[^,]*(icon|symbol)/i.test(getComputedStyle(around).fontFamily)) continue;
              const range = document.createRange();
              range.selectNodeContents(node);
              bring(range, 'center');   // what is scrolled away lies under something else, or nowhere
              const b = range.getClientRects()[0], hit = b && under(b.left + b.width / 2, b.top + b.height / 2);
              if (b?.width && hit && holds(around, hit)) return range;
            }
            return null;
          };
          // Whether `inner` is all there is to `el`, as a link is to its menu item: the same words, and
          // no picture, icon or name besides. A wrong yes may press Delete, so any doubt is a no.
          const sole = (el, inner) => {
            const said = name(inner);
            if (said && name(el) !== said || el.shadowRoot || clean(textBut(el, [inner]))) return false;
            for (let at = inner; at !== el;) {
              at = at.assignedSlot || parent(at);
              if (said && (titled(at) || said) !== said || /url\(/.test(getComputedStyle(at).backgroundImage)) return false;
              for (const pseudo of ['::before', '::after']) {
                const drawing = getComputedStyle(at, pseudo);
                if (/url\(/.test(drawing.backgroundImage) || !/^(none|normal|"\s*")?$/.test(drawing.content)) return false;
              }
            }
            return ![...el.querySelectorAll('*')].some(other => {
              if (holds(inner, other) || holds(other, inner) || !shown(other)) return false;
              const b = other.getBoundingClientRect();
              return b.width && b.height;
            });
          };
          // The link of an item, or the one of several, or the button, that gives the item its words.
          // Not one of an item in it.
          const items = new Set(['menuitem', 'menuitemcheckbox', 'menuitemradio', 'option', 'tab', 'treeitem', 'listitem']);
          const meant = el => {
            if (!items.has(role(el))) return null;
            const own = [...el.querySelectorAll('a[href], button, [role=button], [role=link]')].filter(inner => {
              let item = parent(inner);
              while (item !== el && !items.has(role(item))) item = parent(item);
              return item === el && shown(inner);
            });
            const links = own.filter(inner => role(inner) === 'link'), words = name(el) + ' ' + squash(el.innerText || '');
            return links.length === 1 ? links[0] : own.find(inner => name(inner) && words.includes(name(inner)));
          };
          // A drop-down whose native menu a click there would open.
          const menu = (x, y) => { const hit = under(x, y); return hit?.localName === 'select' && !hit.multiple && !(hit.size > 1) && !hit.disabled; };
          const unseen = el => el.localName === 'input' && !el.checkVisibility({opacityProperty: true});
          // Whether a click on `other`, which lies over `el`, is what a person's click on `el` is too:
          // its label's field or its field's label, a file input nobody sees over its button, another
          // link to the same place, a link over mere text, as a card has, something drawn with no name.
          const standsIn = (other, el) => {
            const mine = control(el);
            return other === mine || holds(other, el) || holds(el, other) || mine && (boxOf(mine) === other || boxOf(other) === mine)
              || unseen(other) || mine?.href && mine.href === other.href
              || (!mine || holds(mine, other)) && other.localName === 'a' || !interactive.has(role(other)) && !name(other);
          };
          // What a click at a point in `el` would hit instead of it.
          const cover = (el, x, y) => {
            const hit = under(x, y), label = hit?.closest('label');
            return !hit || holds(el, hit) || holds(hit, el) || holds(boxOf(el), hit) || label && (label.control === el || holds(label, el)) ? null : hit;
          };
          // The dialog, banner or bar an element is part of, which lies over the page.
          const layer = el => {
            for (let at = el; at && at !== document.body; at = parent(at)) {
              if (['dialog', 'alertdialog'].includes(role(at)) || at.getAttribute('aria-modal') === 'true' || at.hasAttribute('popover')
                || ['fixed', 'sticky'].includes(getComputedStyle(at).position)) return at;
            }
            return null;
          };
          const title = el => {
            const heading = [...el.querySelectorAll('h1, h2, h3, h4, [role=heading]')].find(shown);
            return clean(labelled(el) || heading?.textContent || el.innerText || el.textContent, 60) || hint(el) || el.localName === 'a' && el.pathname || '';
          };
          const spoken = (el, kind) => title(el) ? (kind && kind + ' ') + JSON.stringify(title(el)) : (kind || 'something') + ' without a name';
          // `press`: it is about to be clicked, so it has to be what is on top. `at`: a point in the
          // element, from its top left corner, or on the page's view without a selector. `instead`: what
          // to click in the element, its middle being another control's.
          const center = (sel, press, at, instead) => {
            const framed = el => el?.localName === 'iframe' || el?.localName === 'frame';
            if (!sel) return {doc, line: onView({left: at.x, top: at.y, width: 0, height: 0}), name: '', frame: framed(document.elementFromPoint(at.x, at.y)), menu: menu(at.x, at.y)};
            const el = find(sel), target = instead?.at || drawn(el) || fail('that element has no size on screen');
            const text = target instanceof Range;
            const locate = block => {
              bring(target, block);
              let b = target.getBoundingClientRect();
              if (!b.width && !b.height) fail('that element has no size on screen');
              if (text && (b.bottom < 0 || b.top > innerHeight)) fail('that text could not be scrolled into view');
              if (at) {
                let p = {left: b.left + at.x, top: b.top + at.y, width: 0, height: 0};
                if (p.top < 0 || p.top > innerHeight || p.left < 0 || p.left > innerWidth) {
                  scrollBy({left: p.left - innerWidth / 2, top: p.top - innerHeight / 2, behavior: 'instant'});
                  b = target.getBoundingClientRect();
                  p = {left: b.left + at.x, top: b.top + at.y, width: 0, height: 0};
                }
                return [b, p];
              }
              // A link wrapped over lines has a box per line; the middle of them all can miss it.
              return [b, [...target.getClientRects()].find(r => r.width && r.height) || b];
            };
            const over = line => press && cover(el, line.left + line.width / 2, line.top + line.height / 2);
            let [b, line] = locate('center'), top = over(line);
            if (press && disabled(el)) later('that ' + (role(el) || 'element') + ' is disabled');
            // A bar stuck to an edge can lie over the middle too; another place on the screen may be clear.
            for (const block of top ? ['end', 'start', 'center'] : []) {
              [b, line] = locate(block);
              if (!(top = over(line))) break;
            }
            const on = top && layer(top);
            if (on && !holds(on, el)) {
              later('covered: ' + spoken(on, '') + (['dialog', 'alertdialog'].includes(role(on)) ? ' (a dialog)' : '')
                + ' is on top of that ' + (role(el) || 'element') + ', so the click would go there; close it first');
            }
            // Nor is another control pressed in its place, whether it lies over it or is a part of it.
            const other = top && !at && control(top);
            if (other && !standsIn(other, el)) {
              later('covered: ' + spoken(other, role(other) || 'clickable') + ' is on top of that ' + (role(el) || 'element')
                + ', so the click would go there; name it instead if it is the one you mean');
            }
            // Its middle may be a button's or a link's. A link with the element's words is the element, or with
            // the first of an item's, and so is what there is nothing besides; otherwise a click goes on the
            // element's own words. It never looks for a free spot: a × may be a plain element with a listener,
            // which nothing can tell.
            const pressed = press && !top && !at ? part(el, line.left + line.width / 2, line.top + line.height / 2) : null;
            const names = link => link && role(link) === 'link' && name(link)
              && (items.has(role(el)) ? name(el).startsWith(name(link)) : name(el) === name(link));
            if (pressed && control(el) === el && !sole(el, pressed) && !names(pressed)) {
              const link = meant(el), own = !instead && (words(el) || names(link) && link);
              // An input nobody sees is there to take the element's clicks. Once more, as the page has scrolled.
              if (own || !instead && unseen(pressed)) return center(sel, press, at, own ? {at: own, beside: pressed} : {through: true});
              if (!instead?.through) later('covered: ' + spoken(pressed, role(pressed) || 'element') + ' is in the middle of that ' + (role(el) || 'element')
                + ', so the click would press it; name it instead if it is the one you mean, or click a point: `click SEL X Y`');
            }
            if (pressed && disabled(pressed)) later('that ' + (role(pressed) || 'element') + ' is disabled');
            const made = {doc, x: line.left + line.width / 2, y: line.top + line.height / 2, box: onView(b),
                          line: onView(line), name: called(el) || (text ? '' : called(target)), frame: framed(el)};
            made.menu = menu(made.x, made.y);
            const missed = instead?.beside || press && !at && !top && !pressed && meant(el), took = top || pressed || missed;
            if (took) made.over = (top || pressed ? 'landed on ' : 'went beside ') + spoken(took, role(took) || 'element') + (top ? ', which lies over that element' : ', which is in that element');
            return made;
          };
          // A box on the web view, short of page zoom: a pinched page is larger there, and panned.
          const onView = b => {
            const v = visualViewport;
            return [(b.left - v.offsetLeft) * v.scale, (b.top - v.offsetTop) * v.scale, b.width * v.scale, b.height * v.scale];
          };
          // The element's name for the person watching. Not an editor's: that is what they wrote in it.
          // Nor that of a wrapper round one, whose text includes it.
          const called = el => !el.getAttribute('aria-label')
            && (el.isContentEditable || el.querySelector('textarea, [contenteditable]:not([contenteditable="false"])')) ? '' : name(el);
          // Where an element that isn't clicked is, brought into view so it can be watched. A
          // styled checkbox is often a hidden speck: its label is what people see.
          const small = b => b.width < 5 || b.height < 5;
          const seen = el => small(el.getBoundingClientRect()) && el.labels?.[0] || el;
          const place = el => {
            const b = seen(el).getBoundingClientRect();
            return {line: small(b) ? null : onView(b), name: called(el)};
          };
          const aim = sel => {
            const el = find(sel);
            seen(el).scrollIntoView({block: 'nearest', inline: 'nearest', behavior: 'instant'});
            return place(el);
          };
          // The focused element, through web components.
          const active = () => { let at = document.activeElement; while (at?.shadowRoot?.activeElement) at = at.shadowRoot.activeElement; return at; };
          // The field a command that types means, focused: a box round one field stands for it,
          // as a label does. What takes no typed text says which command it needs.
          const field = sel => {
            let el = find(sel);
            if (el.control) el = el.control;
            else if (!/^(input|textarea|select|iframe)$/.test(el.localName) && !el.isContentEditable) {
              const inner = [...el.querySelectorAll('input, textarea, [contenteditable]:not([contenteditable="false"])')].filter(shown);
              if (inner.length === 1) el = inner[0];
            }
            const kind = el.localName === 'input' ? el.type : el.localName, held = document.activeElement;
            if (kind === 'checkbox' || kind === 'radio') fail('that is a ' + kind + '; tick it with `vane browse check`');
            if (kind === 'select') fail('that is a drop-down; pick from it with `vane browse select SEL VALUE`');
            if (kind === 'file') fail('that takes a file; `vane browse upload --el SEL FILE` gives it one');
            if (el.matches(':disabled') || el.readOnly) later('that field is disabled or read-only');
            if (!shown(el)) later('that field is hidden; something on the page has to show it first');
            // What is focused in a frame keeps it: focusing the frame again would take it away.
            if (!(kind === 'iframe' && el === held)) el.focus();
            // Typed text goes to whatever has focus: an element that didn't take it from `held`
            // must not send the text to that field instead.
            if (document.activeElement === held && !el.isContentEditable && !el.contains(el.getRootNode().activeElement)) {
              fail('that element takes no text; name the field itself');
            }
            return el;
          };
          const text = el => 'value' in el ? String(el.value) : el.innerText;
          const changed = el => { el.dispatchEvent(new Event('input', {bubbles: true})); el.dispatchEvent(new Event('change', {bubbles: true})); };
          // The caret goes after what a field or an editor holds. Focus alone selects all of a
          // number or email field, which takes no selection by offset, and starts an editor at its top.
          const toEnd = el => {
            if (typeof el.value === 'string' && el.setSelectionRange) {
              try { el.setSelectionRange(el.value.length, el.value.length); }
              catch { getSelection().modify('move', 'forward', 'lineboundary'); }
            } else if (el.isContentEditable) {
              const s = getSelection(); s.selectAllChildren(el); s.collapseToEnd();
            }
          };
          // The field about to be typed in, and what became of the typing.
          let entry = null;
          const typing = el => { entry = {el, was: text(el)}; return {doc, frame: el.localName === 'iframe'}; };
          const kept = (want, fills) => {
            const el = entry?.el;
            // One that handed on to the next, as boxes for a digit each do, took it.
            if (!el?.isConnected || active() !== el) return null;
            const now = text(el);
            if (el.type === 'number' && (el.validity.badInput || !now)) return {error: 'that is a number field, which takes only a number'};
            if (now === (fills ? '' : entry.was)) return {note: "the field didn't keep the text; look at the page before typing it again"};
            const got = fills ? now : now.startsWith(entry.was) ? now.slice(entry.was.length) : want;
            return got.length < want.length && want.startsWith(got) ? {note: `the field kept only the first ${got.length} of ${want.length} characters`} : null;
          };
          const select = (found, values) => {
            const el = found.control || found;
            if (el.localName !== 'select') fail('not a <select>; click it, then the choice it shows');
            if (el.matches(':disabled')) later('that drop-down is disabled');
            const options = [...el.options], low = s => squash(s).toLowerCase();
            const picked = values.map(want => {
              const found = options.find(o => o.value === want) || options.find(o => squash(o.label) === squash(want))
                || options.find(o => low(o.value) === low(want)) || options.find(o => low(o.label) === low(want));
              if (!found) {
                fail('no option matches ' + want + '; options: ' + options.slice(0, 20).map(o => JSON.stringify(clean(o.label) || o.value)).join(', ')
                  + (options.length > 20 ? ' and ' + (options.length - 20) + ' more' : ''));
              }
              if (found.disabled || found.closest('optgroup')?.disabled) fail('the option ' + JSON.stringify(clean(found.label)) + ' is disabled');
              return found;
            });
            if (picked.length > 1 && !el.multiple) fail('that drop-down takes one choice');
            for (const o of options) o.selected = picked.includes(o);
            changed(el);
            return picked.map(o => o.value);
          };
          // A checkbox, switch or radio button, or a label's: anything else would only be pressed.
          const box = sel => {
            const el = find(sel), r = role(el.control || el);
            if (!boxes.has(r) && state(el) === null) fail('that is a ' + (r || 'plain element') + ', not a checkbox; `vane browse click` presses it');
            return el;
          };
          // The part of the page a person would scroll: what is under the middle of the window, else the page.
          const scroller = () => {
            for (let at = document.elementFromPoint(innerWidth / 2, innerHeight / 2); at && at !== document.documentElement && at !== document.body; at = parent(at)) {
              if (at.scrollHeight > at.clientHeight + 1 && ['auto', 'scroll'].includes(getComputedStyle(at).overflowY)) return at;
            }
            return null;
          };
          const scroll = (sel, dx, dy, to) => {
            const el = sel ? find(sel) : null, page = document.scrollingElement || document.documentElement;
            const room = page.scrollHeight > innerHeight + 1;
            const box = el || (room ? null : scroller()), part = box || page, tall = box ? box.clientHeight : innerHeight;
            if (to) {
              const top = {down: part.scrollTop + tall * 0.8, up: part.scrollTop - tall * 0.8, top: 0, bottom: part.scrollHeight}[to];
              part.scrollTo({top, behavior: 'instant'});
            } else if (el && !dx && !dy) {
              el.scrollIntoView({block: 'center', behavior: 'instant'});
              return {x: scrollX, y: scrollY};
            } else part.scrollBy({left: dx, top: dy, behavior: 'instant'});
            return {x: Math.round(part.scrollLeft), y: Math.round(part.scrollTop), yMax: Math.round(part.scrollHeight - tall)};
          };
          // Where a drag starts and ends on the view. One of an element the page marks as draggable
          // is done here and now, with the events a real drag sends.
          const drag = async (sel, to, dx, dy) => {
            const el = find(sel), onto = to && find(to);
            const mid = at => { const b = (drawn(at) || at).getBoundingClientRect(); return {left: b.left + b.width / 2, top: b.top + b.height / 2, width: 0, height: 0}; };
            onto?.scrollIntoView({block: 'nearest', inline: 'nearest', behavior: 'instant'});
            const a = mid(el), b = onto ? mid(onto) : {...a, left: a.left + dx, top: a.top + dy};
            if (onto && [a, b].some(p => p.left < 0 || p.top < 0 || p.left > innerWidth || p.top > innerHeight)) {
              fail('both ends of the drag have to be on screen together; scroll first, or make it in two');
            }
            const held = el.closest('[draggable="true"]');
            if (held) {
              const data = new DataTransfer(), pause = () => new Promise(done => setTimeout(done, 50));
              const send = (at, type, p) => at.dispatchEvent(new DragEvent(type, {bubbles: true, cancelable: true, composed: true, view: window,
                dataTransfer: data, clientX: p.left, clientY: p.top}));
              if (send(held, 'dragstart', a)) {
                await pause();
                const under = onto || document.elementFromPoint(b.left, b.top) || document.body;
                send(under, 'dragenter', b);
                await pause();
                const takes = !send(under, 'dragover', b);
                if (takes) send(under, 'drop', b);
                send(held, 'dragend', b);
                if (!takes) fail('nothing there takes that element');
                return null;
              }
            }
            return {from: onView(a), end: onView(b)};
          };
          // Whether the page shows the words, as a person reads them.
          const says = words => squash(document.body?.innerText).toLowerCase().includes(squash(words).toLowerCase());
          // How many of each event the page has seen, so native input can be waited for.
          const counts = {};
          const count = type => {
            if (!(type in counts)) { counts[type] = 0; addEventListener(type, () => counts[type]++, true); }
            return counts[type];
          };
          // Whether the page took the last key pressed since `watchKey`, so it gets no editing command.
          let down;
          const watchKey = () => { if (down === undefined) addEventListener('keydown', e => { down = e; }, true); down = null; };
          const keyTaken = () => { const taken = !!down?.defaultPrevented; down = null; return taken; };
          // Fields the browser's own check turned down: what it says shows in a bubble, never in the page.
          let wrong = [];
          addEventListener('invalid', e => { if (e.isTrusted) wrong.push(e.target); }, true);
          const invalid = () => {
            const found = [...new Set(wrong)].slice(0, 5);
            wrong = [];
            return found.map(el => (role(el) || 'field') + ' ' + JSON.stringify(name(el) || hint(el)) + " isn't valid: " + JSON.stringify(clean(el.validationMessage, 200)));
          };
          // Errors the page's own script didn't catch, which only its console would show.
          let threw = [];
          const fails = text => { if (text && threw.length < 3) threw.push(clean(String(text), 200)); };
          addEventListener('error', e => { if (e instanceof ErrorEvent) fails(e.message); });
          addEventListener('unhandledrejection', e => {
            // An object of the page's, where reading `message` may run its code: only a copy is read.
            let why = null;
            try { why = structuredClone(e.reason); } catch {}
            if (why && typeof why === 'object') why = why.message;
            fails(why && typeof why !== 'object' ? why : 'a promise failed and nothing dealt with it');
          });
          const failures = () => { const found = [...new Set(threw)]; threw = []; return found; };
          // A page with nothing on it yet, neither words nor pictures.
          const empty = () => location.href !== 'about:blank' && document.contentType === 'text/html' && !/\S/.test(document.body?.innerText || '')
            && ![...document.querySelectorAll('a[href], button, input, img, svg, canvas, video, iframe, embed, object')].some(shown);
          // DOM changes since the first call, so an action can wait for the page to go quiet.
          let changes = 0, observer;
          const mutations = () => {
            if (!observer) {
              changes = 0;
              observer = new MutationObserver(() => changes++);
              observer.observe(document, {subtree: true, childList: true, attributes: true, characterData: true});
            }
            return changes;
          };
          // Once an action has settled: a page left watched would pay for every change it makes.
          const unwatch = () => { observer?.disconnect(); observer = null; };
          return {snapshot, find, findAll: all, list, shown, center, aim, place, field, active, text, changed, toEnd, typing, kept, drag, says,
                  select, box, state, ticked, scroll,
                  watchKey, keyTaken, count, doc, secret, invalid, empty, failures, mutations, unwatch};
        })();
        """#

    /// A value as it goes back: JSON, with an element as its opening tag rather than `{}`, and
    /// half an emoji, from cutting text at a length, as what Foundation agrees to read.
    static let out = #"""
        const __tag = el => '<' + el.localName + [...el.attributes].map(a => ` ${a.name}="${a.value.replaceAll('"', '&quot;')}"`).join('') + '>';
        const __text = (k, x) => typeof x === 'string' ? x.toWellFormed() : x instanceof Element ? __tag(x).toWellFormed()
          : x instanceof NodeList || x instanceof HTMLCollection ? [...x] : x;
        const __out = v => { try { return JSON.stringify(v === undefined ? null : v, __text); } catch (e) { return JSON.stringify(String(v), __text); } };
        """#
}
