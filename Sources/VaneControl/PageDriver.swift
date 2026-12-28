import AppKit
import JavaScriptCore
import os
import WebKit
import vane
import VaneTools

/// `vane browse …`: one tab's page, driven the way a person would.
///
/// Reading and finding run in a private content world, `vane-control`, which the page can
/// neither see nor tamper with. Clicks, hovers and keys are AppKit events handed straight to
/// the tab's web view, as the extension debugger does: WebKit treats them as the user's, so
/// the page sees trusted events, and nothing is posted to the system, so the pointer never
/// moves and no window needs to be key. `select` and `scroll` set the page directly, which
/// is what a person's choice in a native popup or a wheel ends up doing anyway.
@MainActor enum PageDriver {
    static let world = WKContentWorld.world(name: "vane-control")
    /// By tab, until it closes (`forget`).
    private static var refs: [UUID: ControlRefs] = [:]
    private static var eventNumber = 0

    typealias Method = ControlMethods.Method

    /// Every action reports what it changed (`acting`); navigation always waits for the load.
    /// A command that can't find its element, or times out, answers with the page as it is.
    static let methods: [Method] = (commands + extras).map { method in
        // eval answers with its value; the extras' answers are data, not a page that changed.
        let acts = method.touch == .acts && method.name != "browse.eval" && !extras.contains { $0.name == method.name }
        let navigates = ["browse.open", "browse.back", "browse.forward", "browse.reload"].contains(method.name)
        return Method(name: method.name, summary: method.summary, method.touch) { r in
            do {
                guard acts else { return try await method.run(r) }
                return try await acting(r, method.name, navigates: navigates) { try await method.run(r) }
            } catch var error as ControlError where ControlError.showsPage.contains(error.code) && error.snapshot == nil {
                if let (tab, _) = try? target(r), waiting(tab) == nil, let page = await capture(tab, r) {
                    error.snapshot = page.heading + "\n" + page.tree
                }
                throw error
            }
        }
    }

    private static let commands: [Method] = [
        // Navigation
        Method(name: "browse.open", summary: "url", .acts) { r in
            let (tab, _) = try target(r)
            tab.navigate(to: try ControlMethods.webURL(r.require("url")))
            return nil
        },
        Method(name: "browse.back", summary: "", .acts) { r in
            let web = try web(r)
            try toWeb(web.backForwardList.backItem?.url)
            _ = web.goBack(); return nil
        },
        Method(name: "browse.forward", summary: "", .acts) { r in
            let web = try web(r)
            try toWeb(web.backForwardList.forwardItem?.url)
            _ = web.goForward(); return nil
        },
        Method(name: "browse.reload", summary: "", .acts) { r in _ = try web(r).reload(); return nil },
        Method(name: "browse.url", summary: "", .reads) { r in try web(r).url?.absoluteString ?? "" },
        Method(name: "browse.title", summary: "", .reads) { r in try web(r).title ?? "" },
        Method(name: "browse.wait", summary: "load | idle | url GLOB | text T | selector S | fn JS, [timeout s]", .reads) { r in
            try await wait(r)
        },
        // Reading
        Method(name: "browse.snapshot", summary: "[interactive] [selector] [depth]", .reads) { r in
            try await snapshot(r)
        },
        Method(name: "browse.text", summary: "[selector]", .reads) { r in
            let (web, tab) = try page(r)
            if let selector = r.string("selector") {
                return try await js(web, """
                    const el = V.find(sel);
                    if (V.secret(el)) throw new Error('that is a password field; its value is not read');
                    return el.innerText;
                    """, ["sel": try resolve(selector, tab)])
            }
            return try await js(web, "return document.body ? document.body.innerText : ''")
        },
        Method(name: "browse.read", summary: "main content as Markdown (Reader's extraction, else main's text) [urls]", .reads) { r in
            let (web, tab) = try page(r)
            if let waiting = waiting(tab) { throw ControlError.refused(waiting) }
            let title = web.title ?? ""
            try onWeb(web)
            let extracted = try await extract(web)
            try onWeb(web)   // the tab may have moved on while it was read
            if let article = extracted, Reader.isEnough(words: article.words) {
                return ControlMarkdown.render(title: article.title.isEmpty ? title : article.title, nodes: article.nodes,
                                              page: web.url, fullURLs: r.bool("urls"))
            }
            let text = try await js(web, "return (document.querySelector('main, [role=main], article') || document.body)?.innerText || ''",
                                    timeout: 5) as? String ?? ""
            // Plain page text, escaped like Reader's: it must not read as headings or links.
            let body = ControlMarkdown.escapeLines(ControlMarkdown.plainText(text.trimmingCharacters(in: .whitespacesAndNewlines)))
            return (title.isEmpty ? "" : ControlMarkdown.heading(title) + "\n\n") + body
        },
        Method(name: "browse.get", summary: "what (attr|value|html|box), selector, [name]", .reads) { r in
            let (web, tab) = try page(r)
            return try await js(web, """
                const el = V.find(sel);
                if (what !== 'box' && V.secret(el)) throw new Error('that is a password field; its value is not read');
                switch (what) {
                  case 'attr': return el.getAttribute(name);
                  case 'value': return 'value' in el ? el.value : null;
                  case 'html': return el.outerHTML;
                  case 'box': { const b = el.getBoundingClientRect(); return {x: b.x, y: b.y, width: b.width, height: b.height}; }
                }
                throw new Error('get takes attr, value, html or box');
                """, ["sel": try resolve(r.require("selector"), tab), "what": try r.require("what"), "name": r.string("name") ?? ""])
        },
        Method(name: "browse.find", summary: "by (role|text|label), value, [name]", .reads) { r in
            let (web, tab) = try page(r)
            let by = try r.require("by"), value = try r.require("value")
            let selector: [String: Any] = switch by {
            case "role": ["kind": "role", "value": value, "name": r.string("name") ?? ""]
            case "text": ["kind": "text", "value": value]
            case "label": ["kind": "label", "value": value]
            default: throw ControlError.bad("find by role, text or label")
            }
            let found = try await js(web, "return V.list(V.findAll(sel))", ["sel": selector])
            return try lines(found, tab: tab, urls: r.bool("urls"))
        },
        Method(name: "browse.screenshot", summary: "[full] [selector] → base64 png", .reads) { r in
            try await screenshot(r)
        },
        Method(name: "browse.pdf", summary: "→ base64 pdf", .reads) { r in
            let (web, tab) = try page(r)
            try noDialog(tab)
            try onWeb(web)
            let data = try await rendered { try await web.pdf() }
            try onWeb(web)
            return ["pdf": data.base64EncodedString()]
        },
        // Actions
        Method(name: "browse.click", summary: "selector, [double] [right]", .acts) { r in
            let (web, tab) = try page(r)
            let selector = try resolve(r.require("selector"), tab), right = r.bool("right")
            // A <select>'s native menu would wait for a person: focus it and say how to pick.
            // A list box (multiple, or size over 1) has no menu and is clicked as it is.
            if !right, let options = try await js(web, """
                const el = V.find(sel);
                if (el.localName !== 'select' || el.multiple || el.size > 1) return null;
                el.focus();
                return [...el.options].slice(0, 20).map(o => o.label.trim() || o.value);
                """, ["sel": selector]) as? [String] {
                return "focused the <select> instead of opening its menu; pick with `vane browse select SEL VALUE…` (options: "
                    + options.map(quoted).joined(separator: ", ") + ")"
            }
            let (point, doc) = try await center(selector, web, right ? "Right-clicking" : "Clicking")
            // The page still gets its contextmenu event; Vane's native menu doesn't open.
            let menus = right ? web as? LinkContextWebView : nil
            // Once the click is in, the user's own next right click opens its menu again.
            defer { menus?.suppressMenusUntil = 0 }
            try await delivered(right ? "contextmenu" : "click", web, in: doc) {
                menus?.suppressMenusUntil = ProcessInfo.processInfo.systemUptime + 2
                try click(web, at: point, count: r.bool("double") ? 2 : 1, right: right)
            }
            return nil
        },
        Method(name: "browse.hover", summary: "selector", .acts) { r in
            let (web, tab) = try page(r)
            let (point, doc) = try await center(resolve(r.require("selector"), tab), web, "Hovering over", presses: false)
            try await delivered("mousemove", web, in: doc) { try mouse(.mouseMoved, web, at: point, count: 0) }
            return nil
        },
        Method(name: "browse.fill", summary: "selector, text (replaces the value) | fields [[selector, text]…]", .acts) { r in
            let (web, tab) = try page(r)
            let fields = try r.params["fields"] as? [[String]] ?? [[r.require("selector"), r.string("text") ?? ""]]
            for field in fields {
                guard field.count == 2 else { throw ControlError.bad("fields are [selector, text] pairs") }
                try await fill(resolve(field[0], tab), field[1], web)
            }
            return nil
        },
        Method(name: "browse.type", summary: "selector, text (types at the end)", .acts) { r in
            let (web, tab) = try page(r)
            let selector = try resolve(r.require("selector"), tab)
            try await aim(selector, web, "Typing into")
            let doc = try await js(web, """
                const el = V.find(sel), held = document.activeElement; el.focus(); V.typable(el, held);
                V.toEnd(el);
                return V.doc;
                """, ["sel": selector]) as? String
            await mounted(web)
            let text = try r.require("text")
            try await delivered("input", web, in: doc) { try insert(text, web) }
            return nil
        },
        Method(name: "browse.press", summary: "key, e.g. Enter, Control+a, Meta+Shift+K", .acts) { r in
            let web = try web(r)
            await mounted(web)
            try await press(KeyPress(r.require("key")), web)
            return nil
        },
        Method(name: "browse.select", summary: "selector, values", .acts) { r in
            let (web, tab) = try page(r)
            let values = r.params["values"] as? [String] ?? r.string("value").map { [$0] } ?? []
            let selector = try resolve(r.require("selector"), tab)
            try await aim(selector, web, "Choosing from")
            return try await js(web, """
                const el = V.find(sel);
                if (el.localName !== 'select') throw new Error('not a <select>');
                const wanted = o => values.includes(o.value) || values.includes(o.label.trim());
                const picked = [...el.options].filter(wanted).map(o => o.value);
                if (!picked.length) throw new Error('no option matches ' + values.join(', '));
                for (const o of el.options) o.selected = wanted(o);
                el.dispatchEvent(new Event('input', {bubbles: true})); el.dispatchEvent(new Event('change', {bubbles: true}));
                return picked;
                """, ["sel": selector, "values": values])
        },
        Method(name: "browse.check", summary: "selector, [off]", .acts) { r in
            let (web, tab) = try page(r)
            try await check(resolve(r.require("selector"), tab), !r.bool("off"), web)
            return nil
        },
        Method(name: "browse.scroll", summary: "[selector] [dx] [dy]", .acts) { r in
            let (web, tab) = try page(r)
            let selector = try r.string("selector").map { try resolve($0, tab) }
            return try await js(web, """
                const el = sel ? V.find(sel) : null;
                if (el && !dx && !dy) el.scrollIntoView({block: 'center', behavior: 'instant'});
                else (el || window).scrollBy({left: dx, top: dy, behavior: 'instant'});
                return {x: scrollX, y: scrollY};
                """, ["sel": selector ?? NSNull(), "dx": r.number("dx", in: -1e6...1e6) ?? 0, "dy": r.number("dy", in: -1e6...1e6) ?? 0])
        },
        Method(name: "browse.upload", summary: "[selector], files [{name, fd}] passed open | cancel", .acts) { r in
            try await upload(r)
        },
        Method(name: "browse.dialog", summary: "accept | dismiss, [text]", .acts) { r in
            let (tab, _) = try target(r)
            let accept = try r.require("action") == "accept"
            // A click that opens one returns before the sheet is up.
            for _ in 0..<20 {
                try Task.checkCancellation()
                if let web = tab.existingWeb { try onWeb(web) }
                if PageDialogSheets.answer(tabID: tab.id, accept: accept, text: r.string("text")) { return nil }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw ControlError.refused("no page dialog is showing in this tab")
        },
        Method(name: "browse.eval", summary: "js, [pageWorld]", .acts) { r in
            try await evaluate(r.require("js"), in: try web(r), world: r.bool("pageWorld") ? .page : world)
        },
    ]

    /// Replaces a field's value with `text`, typed as a person would.
    static func fill(_ selector: [String: Any], _ text: String, _ web: WKWebView) async throws {
        try await aim(selector, web, "Typing into")
        // The document typed text goes to; nil once the field has its value.
        let doc = try await js(web, """
            const el = V.find(sel), held = document.activeElement; el.focus();
            // These take a value from a picker, not typed text.
            const example = {date: '2026-12-31', time: '09:30', 'datetime-local': '2026-12-31T09:30', month: '2026-12',
                             week: '2026-W52', color: '#ff8800', range: '10'}[el.localName === 'input' ? el.type : ''];
            if (example) {
              if (el.matches(':disabled') || el.readOnly) throw new Error('that field is disabled or read-only');
              const old = el.value, form = {color: /^#[0-9a-f]{6}$/i, range: /^-?[0-9]*[.]?[0-9]+$/}[el.type];
              el.value = text;
              if (text && !(form ? form.test(text) : el.value)) {
                el.value = old;
                throw new Error('a ' + el.type + ' field takes a value like ' + example);
              }
              if (el.value !== old) {
                el.dispatchEvent(new Event('input', {bubbles: true})); el.dispatchEvent(new Event('change', {bubbles: true}));
              }
              return null;
            }
            V.typable(el, held);
            if (el.select) el.select();
            else { const range = document.createRange(); range.selectNodeContents(el);
                   const s = getSelection(); s.removeAllRanges(); s.addRange(range); }
            if (!text) { document.execCommand('delete'); if ('value' in el && el.value) { el.value = '';
              el.dispatchEvent(new Event('input', {bubbles: true})); el.dispatchEvent(new Event('change', {bubbles: true})); } }
            return V.doc;
            """, ["sel": selector, "text": text]) as? String
        guard let doc else { return }
        await mounted(web)
        if !text.isEmpty { try await delivered("input", web, in: doc) { try insert(text, web) } }
    }

    /// Clicks a checkbox that isn't `want` yet, then reads it again.
    static func check(_ selector: [String: Any], _ want: Bool, _ web: WKWebView) async throws {
        // The document to click in, or where the box was when the script has clicked it already;
        // nil when nothing needs doing.
        let found = try await js(web, """
            const el = V.find(sel);
            if (V.ticked(el) === want) return null;
            let at;
            try { at = V.center(sel); } catch {}
            const hit = at && el.getRootNode().elementFromPoint(at.x, at.y), link = hit?.closest('a[href]');
            // A styled box is often clipped away under something else: a click there would hit that.
            if (hit && (!link || link.contains(el)) && (el.contains(hit) || hit.closest('label')?.control === el)) return {doc: V.doc};
            const place = V.place(el);
            (el.control || el).click();
            return place;
            """, ["sel": selector, "want": want]) as? [String: Any]
        guard let found else { return }
        let verb = want ? "Ticking" : "Unticking"
        if let doc = found["doc"] as? String {
            let (point, _) = try await center(selector, web, verb)
            // Ticked by the page or the user while the pointer moved: a click would undo it.
            if (try? await js(web, "return V.ticked(V.find(sel))", ["sel": selector], timeout: 0.5, appear: 0)) as? Bool == want { return }
            try await delivered("click", web, in: doc) { try click(web, at: point, count: 1, right: false) }
        } else {
            show(found, web, verb, pressed: true)
        }
        for _ in 0..<20 {
            // No answer: the click opened a dialog, left the page or took the box away.
            guard let now = try? await js(web, "return V.state(V.find(sel))", ["sel": selector], timeout: 0.5, appear: 0) as? Bool,
                  now != want else { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ControlError("page_error", "that is still \(want ? "unchecked" : "checked") after the click")
    }

    // MARK: The tab

    /// The tab named by `tab`, else the front window's active tab. Never one of Vane's own
    /// pages (Settings, passwords, extensions…), an Easel, or a page that isn't on the web
    /// (an extension's own pages, file:, data:…).
    static func target(_ r: ControlRequest) throws -> (Tab, TabStore) {
        let found: (Tab, TabStore)
        if let name = r.string("tab") {
            found = try ControlMethods.tab(name, bySite: true, acts: ControlMethods.find(r.method)?.touch(r) != .reads)
        }
        else {
            guard let store = ControlMethods.front(), let tab = store.active else {
                throw ControlError("no_tab", "no active tab; pass --tab")
            }
            found = (tab, store)
        }
        guard found.0.vanePage == nil, found.0.easelID == nil else {
            throw ControlError.refused("Vane's own pages can't be driven")
        }
        guard onWeb(found.0.currentURL), found.0.existingWeb.map(isOnWeb) ?? true else { throw offWeb }
        return found
    }

    /// http, https, about:blank or nothing yet. Checked again before every script, snapshot
    /// and native event, since the page can change during a request (`call`, `window(of:)`).
    /// A blank pop-up holds what its opener wrote, so it counts only when `creator`, the
    /// opener's scheme, is on the web too.
    nonisolated static func onWeb(_ url: URL?, creator: String? = nil) -> Bool {
        let web = ["http", "https"]
        guard let url, url.absoluteString != "about:blank" else { return creator.map { web.contains($0.lowercased()) } ?? true }
        return web.contains(url.scheme?.lowercased() ?? "")
    }

    /// `url` names a load's destination while the page before it is still on screen, so the
    /// page showing (`Tab.currentURL`) has to be on the web too.
    private static func isOnWeb(_ web: WKWebView) -> Bool {
        let view = web as? LinkContextWebView
        return onWeb(web.url, creator: view?.creatorScheme) && onWeb(view?.navigationOwner?.currentURL, creator: view?.creatorScheme)
    }

    static func onWeb(_ web: WKWebView) throws { guard isOnWeb(web) else { throw offWeb } }

    /// Back and forward go only to web pages.
    private static func toWeb(_ url: URL?) throws {
        guard let url, onWeb(url) else { throw ControlError.refused("that history entry isn't a web page") }
    }

    private static var offWeb: ControlError {
        ControlError.refused("only http and https pages can be driven; `vane open` a web address in a new tab")
    }

    static func web(_ r: ControlRequest) throws -> WKWebView { try page(r).0 }

    static func page(_ r: ControlRequest) throws -> (WKWebView, Tab) {
        let (tab, _) = try target(r)
        guard let web = tab.existingWeb else {
            throw ControlError.refused("\(ControlMethods.label(tab: tab)) is asleep; `vane activate` it first")
        }
        return (web, tab)
    }

    // MARK: Script

    /// Defined once per document in the private world. `find` resolves a selector the
    /// way `ControlSelector` parsed it; `key` numbers elements for refs, per document.
    private static let library = """
        const V = window.__vaneControl ??= (() => {
          const doc = Math.random().toString(36).slice(2) + performance.now().toString(36), keys = new WeakMap(), els = new Map();
          let next = 1;
          const key = el => { let k = keys.get(el); if (!k) { k = next++; keys.set(el, k); els.set(k, new WeakRef(el)); } return k; };
          // XHTML keeps the source case in tagName; the checks below are uppercase.
          const tag = el => (el.localName || '').toUpperCase();
          const clean = s => (s || '').replace(/\\s+/g, ' ').trim().slice(0, 120);
          const types = {checkbox: 'checkbox', radio: 'radio', button: 'button', submit: 'button', reset: 'button',
                         image: 'button', range: 'slider', search: 'searchbox', number: 'spinbutton', hidden: null, file: 'button'};
          const tags = {BUTTON: 'button', SELECT: 'combobox', TEXTAREA: 'textbox', IMG: 'img', NAV: 'navigation',
                        MAIN: 'main', FORM: 'form', UL: 'list', OL: 'list', LI: 'listitem', TABLE: 'table',
                        DIALOG: 'dialog', SUMMARY: 'button', OPTION: 'option', HEADER: 'banner', FOOTER: 'contentinfo'};
          const interactive = new Set(['link', 'button', 'textbox', 'searchbox', 'checkbox', 'radio', 'combobox',
                                       'slider', 'switch', 'tab', 'menuitem', 'option', 'listbox', 'spinbutton']);
          const leaves = new Set([...interactive, 'heading', 'img']);
          const role = el => {
            const explicit = el.getAttribute('role');
            // Only a plain word: a page-written role could otherwise forge `[ref=eN]` lines.
            const token = (explicit || '').trim().split(/\\s+/)[0].toLowerCase();
            if (/^[a-z]{1,32}$/.test(token)) return token;
            // Not a drawing's own <a>, whose address is not a plain string.
            if (el.localName === 'a' && typeof el.href === 'string') return el.hasAttribute('href') ? 'link' : null;
            if (el.localName === 'input') { const t = (el.type || 'text').toLowerCase(); return t in types ? types[t] : 'textbox'; }
            if (/^H[1-6]$/.test(tag(el))) return 'heading';
            if (el.isContentEditable && el.hasAttribute('contenteditable')) return 'textbox';
            return tags[tag(el)] || null;
          };
          const name = el => {
            const label = el.getAttribute('aria-label');
            if (label) return clean(label);
            const by = el.getAttribute('aria-labelledby');
            if (by) return clean(by.split(' ').map(id => document.getElementById(id)?.textContent || '').join(' '));
            if (el.labels?.length) return clean(el.labels[0].innerText);
            if (el.localName === 'img') return clean(el.alt);
            if (el.localName === 'input' && ['submit', 'button', 'reset'].includes(el.type)) return clean(el.value);
            if (['INPUT', 'TEXTAREA', 'SELECT'].includes(tag(el))) return clean(el.placeholder || el.title);
            return clean(el.innerText || el.textContent || el.title);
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
          // Checkboxes and switches drawn from other elements say so with ARIA.
          // A label stands for its checkbox. Null when nothing says.
          const state = el => {
            const box = el.control || el, aria = box.getAttribute('aria-checked');
            return 'checked' in box ? box.checked : aria && aria === 'true';
          };
          const ticked = el => !!state(el);
          const describe = (el, depth) => {
            const r = role(el), out = {depth, role: r || 'text', name: name(el)};
            if (r && interactive.has(r)) {
              out.key = key(el);
              const b = (drawn(el) || el).getBoundingClientRect();
              out.at = b.bottom < 0 ? -1 : b.top > innerHeight ? 1 : 0;
            }
            if (r === 'heading') out.level = Number(tag(el)[1]) || Number(el.getAttribute('aria-level')) || 0;
            if ('value' in el && !secret(el) && ['textbox', 'searchbox', 'combobox', 'spinbutton', 'slider'].includes(r)) out.value = clean(String(el.value));
            if (r === 'checkbox' || r === 'radio' || r === 'switch') out.checked = ticked(el);
            if (el.disabled) out.disabled = true;
            if (r === 'link') out.url = el.href;
            return out;
          };
          const snapshot = (root, onlyInteractive, maxDepth) => {
            const nodes = [];
            const walk = (el, depth) => {
              if (!(el instanceof Element) || el.getAttribute('aria-hidden') === 'true' || !shown(el)) return;
              if (['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE'].includes(tag(el))) return;
              const r = role(el);
              let listed = false;
              if (r && (!onlyInteractive || interactive.has(r))) { nodes.push(describe(el, depth)); listed = true; }
              else if (!onlyInteractive && !r) {
                const own = clean([...el.childNodes].filter(n => n.nodeType === 3).map(n => n.data).join(' '));
                if (own) { nodes.push({depth, role: 'text', name: own}); listed = true; }
              }
              if (r && leaves.has(r)) return;
              if (maxDepth && depth >= maxDepth) return;
              for (const child of [...el.children, ...(el.shadowRoot?.children || [])]) walk(child, depth + (listed ? 1 : 0));
            };
            walk(root, 0);
            return {doc, nodes};
          };
          const fail = message => { throw new Error(message); };
          // The page and every open web component in it, as a snapshot lists them.
          const roots = (root = document) => [root, ...[...root.querySelectorAll('*')].flatMap(el => el.shadowRoot ? roots(el.shadowRoot) : [])];
          const deep = css => roots().flatMap(root => [...root.querySelectorAll(css)]);
          const all = sel => {
            switch (sel.kind) {
              case 'css': {
                const found = [...document.querySelectorAll(sel.value)];
                return found.length ? found : deep(sel.value);
              }
              case 'xpath': {
                const found = document.evaluate(sel.value, document, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
                return Array.from({length: found.snapshotLength}, (_, i) => found.snapshotItem(i)).filter(n => n instanceof Element);
              }
              case 'text': {
                const want = sel.value.toLowerCase(), out = [];
                for (const root of roots()) {
                  const walker = document.createTreeWalker(root === document ? document.body || document.documentElement : root, NodeFilter.SHOW_TEXT);
                  while (walker.nextNode()) {
                    const parent = walker.currentNode.parentElement;
                    if (parent && walker.currentNode.data.toLowerCase().includes(want) && shown(parent)) {
                      const el = parent.closest('a,button,label,summary,[role],input,select,textarea') || parent;
                      if (!out.includes(el)) out.push(el);
                    }
                  }
                }
                return out;
              }
              case 'role': {
                const want = (sel.name || '').toLowerCase();
                const found = deep('*').filter(el => role(el) === sel.value && shown(el)
                  && (!want || name(el).toLowerCase().includes(want)));
                return want ? found.sort((a, b) => (name(b).toLowerCase() === want) - (name(a).toLowerCase() === want)) : found;
              }
              case 'label': {
                const want = sel.value.toLowerCase();
                return deep('input,select,textarea,[contenteditable],[aria-label],[aria-labelledby]')
                  .filter(el => shown(el) && name(el).toLowerCase().includes(want));
              }
              case 'ref': {
                if (sel.doc !== doc) fail('stale: the page has changed since that snapshot; run `vane browse snapshot` again');
                const el = els.get(sel.key)?.deref();
                if (!el || !el.isConnected) fail('stale: that element is gone; run `vane browse snapshot` again');
                return [el];
              }
            }
            fail('unknown selector');
          };
          const find = sel => all(sel)[0] || fail('no element matches ' + sel.kind + '=' + sel.value);
          const list = els => ({doc, nodes: els.slice(0, 50).map(el => describe(el, 0))});
          const center = sel => {
            const el = find(sel), target = drawn(el) || fail('that element has no size on screen');
            const text = target instanceof Range;
            let near = text ? target.startContainer.parentElement || target.startContainer.getRootNode().host : target;
            while (text && contents(near)) near = near.parentElement || near.getRootNode().host;
            near.scrollIntoView({block: 'center', inline: 'center', behavior: 'instant'});
            let b = target.getBoundingClientRect();
            if (!b.width && !b.height) fail('that element has no size on screen');
            // Text is brought in by what holds it, which can be taller than the window.
            if (text && (b.top < 0 || b.bottom > innerHeight)) {
              scrollBy({top: b.top + b.height / 2 - innerHeight / 2, behavior: 'instant'});
              b = target.getBoundingClientRect();
              if (b.bottom < 0 || b.top > innerHeight) fail('that text could not be scrolled into view');
            }
            // A link wrapped over lines has a box per line; the middle of them all can miss it.
            const line = [...target.getClientRects()].find(r => r.width && r.height) || b;
            return {doc, x: line.left + line.width / 2, y: line.top + line.height / 2, box: onView(b),
                    line: onView(line), name: called(el) || (text ? '' : called(target))};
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
          // Typed text goes to whatever has focus: an element that didn't take it from `held`
          // must not send the text to that field instead.
          const typable = (el, held) => {
            if (el.matches(':disabled') || el.readOnly) fail('that field is disabled or read-only');
            if (document.activeElement === held && !el.isContentEditable && !el.contains(el.getRootNode().activeElement)) {
              fail('that element takes no text; name the field itself');
            }
          };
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
          // DOM changes since the first call, so an action can wait for the page to go quiet.
          let changed = 0, observer;
          const mutations = () => {
            if (!observer) {
              observer = new MutationObserver(() => changed++);
              observer.observe(document, {subtree: true, childList: true, attributes: true, characterData: true});
            }
            return changed;
          };
          // Once an action has settled: a page left watched would pay for every change it makes.
          const unwatch = () => { observer?.disconnect(); observer = null; };
          return {snapshot, find, state, ticked, watchKey, keyTaken, findAll: all, list, center, aim, place, typable, toEnd, count, doc, secret, mutations, unwatch};
        })();
        """

    /// Runs `body` as an async function in the private world with `V` in scope and
    /// `arguments` as named variables. The value comes back through JSON, so only data does.
    /// An element that isn't there yet is waited for, up to `appear` seconds, as agent-browser
    /// and Playwright do: a click usually reveals what the next command acts on a frame or a
    /// fetch later, and a chained `batch` has no snapshot in between to notice. Every body
    /// looks its element up before acting, so a retry never repeats a side effect.
    static func js(_ web: WKWebView, _ body: String, _ arguments: [String: Any] = [:],
                   timeout: Double = 20, appear: Double = 5) async throws -> Any? {
        let source = library + "\nreturn __out(await (async () => {\n" + body + "\n})());"
        let deadline = Date.now.addingTimeInterval(appear)
        while true {
            do {
                return try await call(web, source, arguments, world, timeout: timeout)
            } catch let error as ControlError where error.message.hasPrefix("no element matches") && Date.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// The first of `start`'s answer, `late()` after `timeout` seconds, and Stop; the rest
    /// are dropped. A page showing alert(), confirm() or prompt() runs no script until it is
    /// answered, so nothing that waits on the page may wait forever.
    private static func first<T: Sendable>(timeout: Double, late: @escaping @Sendable () -> Result<T, Error>,
                                           _ start: (@escaping @Sendable (Result<T, Error>) -> Void) -> Void) async throws -> T {
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<T, Error>?>(initialState: nil)
        let finish: @Sendable (Result<T, Error>) -> Void = { result in
            waiting.withLock { held -> CheckedContinuation<T, Error>? in defer { held = nil }; return held }?.resume(with: result)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting.withLock { $0 = continuation }
                if Task.isCancelled { finish(.failure(CancellationError())); return }
                start(finish)
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(late()) }
            }
        } onCancel: { finish(.failure(CancellationError())) }
    }

    nonisolated private static var busy: ControlError {
        ControlError("busy", "the page didn't answer; if it is showing a dialog, use `vane browse dialog accept|dismiss`")
    }

    private static func call(_ web: WKWebView, _ source: String, _ arguments: [String: Any],
                             _ world: WKContentWorld, timeout: Double = 20) async throws -> Any? {
        // Stop cancels the request: a multi-step command ends at its next page call.
        try Task.checkCancellation()
        try onWeb(web)
        // Checked again in the document the script runs in, which may have replaced the one
        // checked above; about:blank counts only when it isn't an extension's and its opener
        // is on the web (a file's origin reads as null, like an opaque one). A thrown string,
        // not an Error: the source below shares this function and could declare its own `Error`.
        let blank = onWeb(nil, creator: (web as? LinkContextWebView)?.creatorScheme)
        let wrapped = """
            if (!/^https?:$/.test(location.protocol)
                && !(\(blank) && location.href === 'about:blank' && /^(null|https?:.*)$/.test(self.origin))) throw 'off_web';
            // Half an emoji, from cutting text at a length, is JSON that Foundation refuses to read.
            const __text = (k, x) => typeof x === 'string' ? x.toWellFormed() : x;
            const __out = v => { try { return JSON.stringify(v === undefined ? null : v, __text); } catch (e) { return JSON.stringify(String(v), __text); } };
            \(source)
            """
        let text: String = try await first(timeout: timeout, late: { .failure(busy) }) { finish in
            web.callAsyncJavaScript(wrapped, arguments: arguments, in: nil, in: world) { result in
                finish(result.map { $0 as? String ?? "null" }.mapError(pageError))
            }
        }
        return try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
    }

    private static func pageError(_ error: Error) -> ControlError {
        let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
        if let range = message.range(of: "stale: ") { return ControlError("stale_ref", String(message[range.upperBound...])) }
        // Only a plain Error's own prefix: `TypeError: ` says what went wrong.
        let text = message.hasPrefix("Error: ") ? String(message.dropFirst(7)) : message
        if text == "off_web" { return offWeb }
        return ControlError(text.hasPrefix("no element matches") ? "no_element" : "page_error", text)
    }

    /// `vane browse eval`: an expression's value, or a function body's `return`. Compiled by
    /// WebKit as a function body, so no `eval()` and no page CSP is involved.
    static func evaluate(_ source: String, in web: WKWebView, world: WKContentWorld,
                         timeout: Double = 20) async throws -> Any? {
        try await call(web, "return __out(await " + evalBody(source) + ");", [:], world, timeout: timeout)
    }

    /// The agent's script as an expression if it parses as one, else as statements. Decided
    /// by parsing alone (JavaScriptCore's syntax check runs nothing), so the script runs
    /// once: a SyntaxError it throws at run time is its own, not a reason to run it again.
    ///
    /// The text is parsed on its own first, an expression between brackets as well as
    /// parentheses.
    nonisolated static func evalBody(_ source: String) throws -> String {
        let context = JSContext()
        context?.setObject(source as NSString, forKeyedSubscript: "source" as NSString)
        let verdict = context?.evaluateScript(#"""
            (() => {
              const AsyncFunction = (async () => {}).constructor;
              const error = body => { try { new AsyncFunction(body); return ''; } catch (e) { return String(e); } };
              if (!error('return (\n' + source + '\n);') && !error('return [\n' + source + '\n];')) return 'expression';
              return error(source);
            })()
            """#)?.toString() ?? "SyntaxError"
        switch verdict {
        case "expression": return "(async () => (\n\(source)\n))()"
        case "": return "(async () => {\n\(source)\n})()"
        default: throw ControlError("page_error", verdict)
        }
    }

    // MARK: Selectors and refs

    /// A selector as the page script takes it. A ref is looked up here and carries the
    /// document it was given out in, so the page can refuse one from an older document.
    static func resolve(_ raw: String, _ tab: Tab) throws -> [String: Any] {
        switch try ControlSelector.parse(raw) {
        case .ref(let n):
            let (document, key) = try (refs[tab.id] ?? ControlRefs()).resolve(n)
            return ["kind": "ref", "doc": document, "key": key]
        case .css(let s): return ["kind": "css", "value": s]
        case .text(let s): return ["kind": "text", "value": s]
        case .xpath(let s): return ["kind": "xpath", "value": s]
        case .role(let role, let name): return ["kind": "role", "value": role, "name": name ?? ""]
        }
    }

    private static func snapshot(_ r: ControlRequest) async throws -> Any? {
        let (web, tab) = try page(r)
        let root = try r.string("selector").map { try resolve($0, tab) }
        let result = try await js(web, "return V.snapshot(root ? V.find(root) : (document.body || document.documentElement), onlyInteractive, depth)",
                                  ["root": root ?? NSNull(), "onlyInteractive": r.bool("interactive"),
                                   "depth": r.integer("depth", in: 0...1000) ?? 0])
        let whole = r.bool("all") || !r.bool("interactive") || root != nil
        return heading(web) + "\n" + tree(try rows(result, tab: tab, urls: r.bool("urls")).rows, trim: !whole)
    }

    private static func heading(_ web: WKWebView) -> String { "\(web.title ?? "") — \(web.url?.absoluteString ?? "")" }

    private static func lines(_ result: Any?, tab: Tab, urls: Bool) throws -> String {
        try rows(result, tab: tab, urls: urls).rows.map(\.line).joined(separator: "\n")
    }

    /// `at`: -1 above the viewport, 0 in it, 1 below.
    private typealias Node = (depth: Int, key: Int?, at: Int, line: String)

    /// Snapshot rows, indented by depth: the tree agents read and point at. `trim` keeps a
    /// big page to what is on screen (`ControlSnapshot.trim`) and says how much is left out.
    private static func tree(_ rows: [Node], trim: Bool) -> String {
        guard !rows.isEmpty else { return "(nothing to show)" }
        let (keep, above, below) = trim ? ControlSnapshot.trim(rows.map(\.at)) : (Array(rows.indices), 0, 0)
        return ((above > 0 ? ["… \(above) more above (scroll or --all)"] : [])
            + keep.map { String(repeating: "  ", count: rows[$0].depth) + rows[$0].line }
            + (below > 0 ? ["… \(below) more below (scroll or --all)"] : [])).joined(separator: "\n")
    }

    /// `- link "Next" [ref=e3] → /next` per node, unindented, with the page's key for those
    /// with a ref. Links are shortened (`ControlSnapshot.shortURL`) unless `urls`.
    private static func rows(_ result: Any?, tab: Tab, urls: Bool) throws -> (document: String, rows: [Node]) {
        guard let result = result as? [String: Any], let document = result["doc"] as? String,
              let nodes = result["nodes"] as? [[String: Any]] else { throw ControlError("page_error", "unreadable snapshot") }
        var table = refs[tab.id] ?? ControlRefs()
        let keyed = nodes.compactMap { $0["key"] as? Int }
        let numbers = Dictionary(zip(keyed, table.assign(document: document, keys: keyed)), uniquingKeysWith: { a, _ in a })
        refs[tab.id] = table
        return (document, nodes.map { node in
            var line = "- " + (node["role"] as? String ?? "text")
            if let name = node["name"] as? String, !name.isEmpty { line += " " + quoted(name) }
            if let level = node["level"] as? Int, level > 0 { line += " [level=\(level)]" }
            if let checked = node["checked"] as? Bool { line += checked ? " [checked]" : " [unchecked]" }
            if node["disabled"] as? Bool == true { line += " [disabled]" }
            if let value = node["value"] as? String, !value.isEmpty { line += " value=" + quoted(value) }
            if let key = node["key"] as? Int, let ref = numbers[key] { line += " [ref=e\(ref)]" }
            if let url = (node["url"] as? String).flatMap(ControlSnapshot.safeURL) {
                line += " → " + (urls ? url : ControlSnapshot.shortURL(url, page: tab.existingWeb?.url))
            }
            return (node["depth"] as? Int ?? 0, node["key"] as? Int, node["at"] as? Int ?? 0, line)
        })
    }

    /// Page text as a JSON string, so a name can't close its quotes and forge a `[ref=eN]`.
    nonisolated static func quoted(_ text: String) -> String {
        (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    // MARK: What an action changed

    /// A tab's interactive elements at one moment, as `snapshot -i` shows them.
    private struct Capture {
        let document: String
        let url: String
        let heading: String
        let rows: [ControlChanges.Row]
        let tree: String
    }

    /// The last look at each tab, for an action taken while the page can't be read (a page
    /// dialog runs no script until it is answered).
    private static var captures: [UUID: Capture] = [:]
    static func forget(tab: UUID) { refs[tab] = nil; captures[tab] = nil }

    /// Every interactive element, so a change anywhere on the page shows; `tree` is trimmed
    /// to the viewport unless the request says `all`. `watch` starts counting DOM changes
    /// for `settle`.
    private static func capture(_ tab: Tab, _ r: ControlRequest, watch: Bool = false) async -> Capture? {
        guard let web = tab.existingWeb,
              let result = try? await js(web, (watch ? "V.mutations(); " : "") + "return V.snapshot(document.body || document.documentElement, true, 0)",
                                         timeout: 2, appear: 0),
              let (document, nodes) = try? rows(result, tab: tab, urls: r.bool("urls")) else { return nil }
        let capture = Capture(document: document, url: web.url?.absoluteString ?? "", heading: heading(web),
                              rows: nodes.compactMap { node in node.key.map { ControlChanges.Row(key: $0, line: node.line) } },
                              tree: tree(nodes, trim: !r.bool("all")))
        captures[tab.id] = capture
        return capture
    }

    /// Runs an action, waits for the page to settle and answers with what changed among its
    /// interactive elements, so an agent needs no `wait` and `snapshot` after every step.
    /// A new page, a new url or a change too big to list prints the page instead; so does
    /// `scroll`, whose point is what is now on screen. `noSnapshot` answers as before.
    private static func acting(_ r: ControlRequest, _ method: String, navigates: Bool,
                               _ action: () async throws -> Any?) async throws -> Any? {
        guard !r.bool("noSnapshot") else { return try await action() }
        let (tab, _) = try target(r)
        let downloads = Set(Downloads.manager(for: tab.profileID).items.map(\.id))
        let tabs = Set(ControlMethods.stores().flatMap(\.everyTab).map(\.id))
        let before = waiting(tab) != nil ? captures[tab.id] : await capture(tab, r, watch: true)
        // `capture` can't throw, so a Stop during it is noticed here, before the action.
        try Task.checkCancellation()
        let value: Any?
        do { value = try await action() } catch {
            if let web = tab.existingWeb { unwatch(web) }
            throw error
        }
        guard let web = tab.existingWeb else { return tab.tornDown ? ["text": "the tab closed"] as [String: Any] : value }
        var out: [String: Any] = [:], text: String
        if let value, !(value is NSNull) { out["result"] = value }
        if let note = try await settle(web, tab, navigates: navigates) {
            text = note
        } else if let after = await capture(tab, r) {
            let changes = before.map { ControlChanges.diff(before: $0.rows, after: after.rows) } ?? []
            let navigated = before.map { $0.document != after.document } ?? navigates
            // The address was a file's, or answered with nothing: the page never left.
            if navigates, !navigated, before?.url == after.url, !web.isLoading { try await fileStarted(web, tab, since: downloads) }
            if web.isLoading, let before, before.document == after.document, navigates || tab.currentURL != web.url {
                // The wait ran out first: the address is the new page's, but all that shows is still the old one.
                text = "still loading; the page before is showing until then (`vane browse wait` waits for the new one)"
            } else if navigated || before == nil || method == "browse.scroll"
                || ControlChanges.printsPage(changes, urlChanged: before?.url != after.url) {
                text = (navigated ? "navigated to " : "") + after.heading + "\n" + after.tree
                out["url"] = after.url
                out["title"] = web.title ?? ""
                if navigated { out["navigated"] = true }
            } else {
                text = ControlChanges.text(changes)
                out["changes"] = changes.map { ["change": $0.kind.rawValue, "line": $0.row.line] }
            }
        } else {
            text = "ok (the page didn't answer in time; `vane browse snapshot -i` looks again)"
        }
        if tab.tornDown { text = "the tab closed" }
        // A tab with no page yet was only restored, as when the user switches Space meanwhile.
        let opened = ControlMethods.everyTab().filter { !tabs.contains($0.tab.id) && $0.tab.existingWeb != nil }
            .map { "opened \(ControlMethods.label(tab: $0.tab))" }
        let notes = opened + (await notes(tab, web, downloads: downloads, selector: try? r.string("selector").map { try resolve($0, tab) }))
        out["text"] = ([text] + notes).joined(separator: "\n")
        if !notes.isEmpty { out["notes"] = notes }
        return out
    }

    /// What else an action set off: a file chooser the agent must answer, a download, a
    /// picker that was refused.
    private static func notes(_ tab: Tab, _ web: WKWebView, downloads: Set<UUID>, selector: [String: Any]?) async -> [String] {
        var notes = AgentControlActivity.shared.takeNotes(tab.id)
        if let held = AgentControlActivity.shared.choosers[tab.id] {
            // The input clicked, else the focused one, else the page's only one.
            let input = (try? await js(web, """
                const inputs = document.querySelectorAll('input[type=file]');
                const el = [sel && V.findAll(sel)[0], document.activeElement, inputs.length === 1 && inputs[0]]
                  .find(e => e && e.localName === 'input' && e.type === 'file');
                return el ? V.list([el]) : null;
                """, ["sel": selector ?? NSNull()], timeout: 1, appear: 0)).flatMap { try? lines($0, tab: tab, urls: false) }
            notes.append("file chooser opened for \(input.map { String($0.dropFirst(2)) } ?? "the page's file input")"
                + " (multiple: \(held.multiple ? "yes" : "no")): answer with `vane browse upload FILE…` or `vane browse upload --cancel`")
        }
        // Only a download this tab started is the action's; one with no page behind it is only noted.
        for item in Downloads.manager(for: tab.profileID).items where !downloads.contains(item.id) {
            if item.sourceWeb === web {
                notes.append(item.status == .done ? "downloaded \(item.name)" : "download started: \(item.name)")
            } else if item.sourceWeb == nil {
                notes.append("download started: \(item.name)")
            }
        }
        return notes
    }

    /// Waits a moment for the row of a download that a load without a page turned into.
    private static func fileStarted(_ web: WKWebView, _ tab: Tab, since known: Set<UUID>) async throws {
        for _ in 0..<20 where !Downloads.manager(for: tab.profileID).items.contains(where: { $0.sourceWeb === web && !known.contains($0.id) }) {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// `activate` on a tab that was asleep: its page loads again, so that the next command reads it
    /// and not the blank one before it.
    static func woken(_ tab: Tab) async throws -> String? {
        guard let web = tab.existingWeb, isOnWeb(web) else { return nil }
        return try await settle(web, tab, navigates: true)
    }

    /// `vane open`: the tab's id and, once it has loaded, its interactive snapshot. Always
    /// the same shape: `tab` and `text`, with `title` and `url` once the page answered.
    static func opened(_ tab: Tab, _ r: ControlRequest, loading: Bool = true) async throws -> Any {
        try Task.checkCancellation()
        // The tab `open` made or reused: its row shows the agent is using it, like any `--tab`.
        AgentControlActivity.shared.mark(tab, acting: false)
        let id = ControlMethods.label(tab: tab)
        guard !r.bool("noSnapshot"), let web = tab.existingWeb else { return ["tab": id, "text": id] }
        let downloads = Set(Downloads.manager(for: tab.profileID).items.map(\.id))
        let note = try await settle(web, tab, navigates: loading)
        if tab.tornDown || web.url == nil {
            // A file's address: the tab gets no page, and closes by itself.
            try await fileStarted(web, tab, since: downloads)
            let notes = await notes(tab, web, downloads: downloads, selector: nil)
            let lines: [String] = [id, tab.tornDown ? "the tab closed" : note ?? "no page came from that address"] + notes
            return ["tab": id, "text": lines.joined(separator: "\n"), "notes": notes] as [String: Any]
        }
        if let note { return ["tab": id, "text": id + "\n" + note] }
        guard let after = await capture(tab, r) else { return ["tab": id, "text": id] }
        let rest = web.isLoading ? "\nstill loading; `vane browse wait` waits for the rest" : ""
        return ["tab": id, "text": id + "\n" + after.heading + "\n" + after.tree + rest,
                "title": web.title ?? "", "url": web.url?.absoluteString ?? ""]
    }

    /// Something only the user can answer, which holds the page or its load until they do.
    /// Only what belongs to this tab: another tab's sheet in the same window is not this page's.
    static func waiting(_ tab: Tab) -> String? {
        if PageDialogSheets.showing(tabID: tab.id) {
            return "a page dialog is showing; answer it with `vane browse dialog accept|dismiss [TEXT]`"
        }
        if let question = SitePermissions.waiting(tabID: tab.id) { return "waiting on you: \(question)" }
        if CertificateTrust.memories.object(forKey: tab)?.prompt != nil {
            return "waiting on you: a sign-in or certificate question in the window"
        }
        if PagePrinting.waiting.contains(tab.id) { return "waiting on you: a print panel the page opened in the window" }
        if FileUploads.showing(tabID: tab.id) { return "waiting on you: a file chooser the page opened in the window" }
        return nil
    }

    /// Waits for what an action set off: a navigation's load (up to 10 s), else a quiet
    /// page (no DOM changes for 150 ms, at most 1.5 s). Something only the user can answer
    /// (`waiting`) ends the wait with a note. Stop cancels it.
    private static func settle(_ web: WKWebView, _ tab: Tab, navigates: Bool) async throws -> String? {
        // Whatever ends the wait, the page stops being watched: left on, its observer would
        // cost a user's animated page work on every frame after the agent is gone.
        defer { unwatch(web) }
        return try await settling(web, tab, navigates: navigates)
    }

    /// Fire and forget, so it still runs after Stop has cancelled the request.
    private static func unwatch(_ web: WKWebView) {
        web.evaluateJavaScript("window.__vaneControl?.unwatch()", in: nil, in: world) { _ in }
    }

    private static func settling(_ web: WKWebView, _ tab: Tab, navigates: Bool) async throws -> String? {
        let start = Date.now
        if navigates {
            // The load begins a moment after it is asked for.
            let url = web.url
            while !web.isLoading, web.url == url, Date.now < start + 1 { try await Task.sleep(for: .milliseconds(20)) }
        } else {
            var last: Int?, quiet = Date.now
            while !web.isLoading, Date.now < start + 1.5 {
                if let note = waiting(tab) ?? left(web, tab) { return note }
                let now = try? await js(web, "return V.mutations()", timeout: 0.5, appear: 0) as? Int
                if now != last { last = now; quiet = .now } else if Date.now >= quiet + 0.15 { break }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        while Date.now < start + 10 {
            if let note = waiting(tab) ?? left(web, tab) { return note }
            if !web.isLoading, (try? await js(web, "return document.readyState", timeout: 0.5, appear: 0)) as? String == "complete" {
                return nil
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    /// An action that took the tab off the web (a link to an extension's page): the agent is
    /// told, and shown nothing of it. Nor does a page that closed itself, as a sign-in's
    /// pop-up does, answer any more.
    private static func left(_ web: WKWebView, _ tab: Tab) -> String? {
        guard tab.existingWeb === web else {
            return tab.tornDown ? "the tab closed" : "the tab's page was unloaded; `vane activate` it first"
        }
        return isOnWeb(web) ? nil : "the tab left the web; only http and https pages can be driven"
    }

    /// Reader's extraction, given up after 5 s (it has no timeout of its own) or at Stop.
    private static func extract(_ web: WKWebView) async throws -> Reader.Extraction? {
        /// The extraction is plain data, handed over once.
        struct Handed: @unchecked Sendable { let value: Reader.Extraction? }
        return try await first(timeout: 5, late: { .success(Handed(value: nil)) }) { finish in
            Task { @MainActor in finish(.success(Handed(value: await ReaderHooks.extract(web)))) }
        }.value
    }

    // MARK: Uploads

    /// `upload FILE…` answers the chooser the page has open; `upload --cancel` cancels it;
    /// `upload --el SEL FILE…` opens a file input's chooser and answers it. The files are the
    /// client's, passed open and copied (`ControlUploads`), so WebKit streams them from disk.
    /// Only when the page won't open a chooser do small files go in through script.
    private static func upload(_ r: ControlRequest) async throws -> Any? {
        let (web, tab) = try page(r)
        let activity = AgentControlActivity.shared
        if r.bool("cancel") {
            guard activity.answerChooser(tab.id, with: nil) else { throw ControlError.refused("no file chooser is open in this tab") }
            return "cancelled the file chooser"
        }
        guard let selector = try r.string("selector").map({ try resolve($0, tab) }) else {
            guard let held = activity.choosers[tab.id] else {
                throw ControlError.refused("no file chooser is open in this tab; click the file input, or pass its selector")
            }
            let urls = try await ControlUploads.receive(r, for: tab.id, multiple: held.multiple)
            // Stop during a long copy answers nothing.
            try Task.checkCancellation()
            try onWeb(web)
            guard activity.answerChooser(tab.id, with: urls) else { throw ControlError.refused("the file chooser closed") }
            return "chose " + urls.map(\.lastPathComponent).joined(separator: ", ")
        }
        let multiple = try await js(web, """
            const el = V.find(sel);
            if (el.localName !== 'input' || el.type !== 'file') throw new Error('not a file input');
            return el.multiple;
            """, ["sel": selector]) as? Bool ?? false
        let urls = try await ControlUploads.receive(r, for: tab.id, multiple: multiple)
        try Task.checkCancellation()
        _ = activity.answerChooser(tab.id, with: nil)
        // Script runs as a user gesture, so the page opens its chooser, which is held for the agent.
        _ = try await js(web, "V.find(sel).click()", ["sel": selector])
        for _ in 0..<40 where activity.choosers[tab.id] == nil { try await Task.sleep(for: .milliseconds(50)) }
        if activity.answerChooser(tab.id, with: urls) { return "chose " + urls.map(\.lastPathComponent).joined(separator: ", ") }
        let sizes = urls.map { ((try? FileManager.default.attributesOfItem(atPath: $0.path)[.size]) as? Int) ?? .max }
        guard sizes.allSatisfy({ $0 < 5_000_000 }) else {
            throw ControlError.refused("the page didn't open a file chooser, and files over 5 MB go only through one")
        }
        let files = try urls.map { ["name": $0.lastPathComponent, "base64": try Data(contentsOf: $0).base64EncodedString()] }
        return try await js(web, """
            const el = V.find(sel);
            const dt = new DataTransfer();
            for (const f of files) dt.items.add(new File([Uint8Array.from(atob(f.base64), c => c.charCodeAt(0))], f.name));
            el.files = dt.files;
            el.dispatchEvent(new Event('input', {bubbles: true})); el.dispatchEvent(new Event('change', {bubbles: true}));
            return 'chose ' + [...el.files].map(f => f.name).join(', ');
            """, ["sel": selector, "files": files])
    }

    // MARK: Waiting

    private static func wait(_ r: ControlRequest) async throws -> Any? {
        let (web, tab) = try page(r)
        // A connection with a request running is never idle, so a long wait keeps its place to answer.
        let deadline = Date.now.addingTimeInterval(r.number("timeout", in: 0.1...600) ?? 10)
        // A page showing a dialog doesn't answer: no check may outlast the wait.
        var left: Double { max(0.1, deadline.timeIntervalSinceNow) }
        let check: () async throws -> Bool
        if let glob = r.string("url") {
            // The url changes when the navigation commits, before the new document has loaded:
            // waiting for the url alone handed agents the old page's text.
            check = {
                guard fnmatch(glob, web.url?.absoluteString ?? "", 0) == 0, !web.isLoading else { return false }
                return try await js(web, "return document.readyState", timeout: left) as? String == "complete"
            }
        } else if let text = r.string("text") {
            check = { try await js(web, "return (document.body?.innerText || '').includes(text)", ["text": text], timeout: left) as? Bool == true }
        } else if let selector = r.string("selector") {
            let sel = try resolve(selector, tab)
            check = {
                do { return try await js(web, "return V.findAll(sel).length > 0", ["sel": sel], timeout: left) as? Bool == true }
                catch let error as ControlError where error.message.hasPrefix("SyntaxError") {
                    throw ControlError.bad("\(selector) isn't a selector the page can read")
                }
            }
        } else if let source = r.string("fn") {
            _ = try evalBody(source)   // one that doesn't parse never comes true
            check = { truthy(try await evaluate(source, in: web, world: world, timeout: left)) }
        } else if r.bool("idle") {
            // ponytail: "idle" is the page loaded and no request finishing for 500 ms; a request
            // still in flight is invisible to resource timing. Wrap fetch in the page if that bites.
            var seen = -1, since = Date.now
            check = {
                guard !web.isLoading, let count = try await js(web, """
                    performance.setResourceTimingBufferSize(5000);  // past the default 250, the count would stop changing
                    return document.readyState === 'complete' ? performance.getEntriesByType('resource').length : -1
                    """, timeout: left) as? Int, count >= 0 else { return false }
                if count != seen { seen = count; since = .now }
                return Date.now.timeIntervalSince(since) >= 0.5
            }
        } else {
            check = {
                guard !web.isLoading else { return false }
                return try await js(web, "return document.readyState", timeout: left) as? String == "complete"
            }
        }
        let this = ControlRequest(id: r.id, method: r.method, params: ["tab": ControlMethods.label(tab: tab)])
        while true {
            // Looked up again: the tab may have closed, gone to sleep or been locked away since.
            _ = try page(this)
            try onWeb(web)
            // A page mid-navigation throws; that is not yet, not a failure. A selector that can't be
            // read, or a ref whose page or element is gone, never will be.
            do { if try await check() { return nil } } catch let error as ControlError
                where ["bad_request", "stale_ref"].contains(error.code) { throw error } catch {}
            guard Date.now < deadline else { throw ControlError("timeout", "wait timed out") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func truthy(_ value: Any?) -> Bool {
        switch value {
        case nil, is NSNull: false
        case let b as Bool: b
        case let n as NSNumber: n.doubleValue != 0
        case let s as String: !s.isEmpty
        default: true
        }
    }

    // MARK: Pictures

    /// WebKit draws nothing until a page dialog is answered. Other questions don't hold the page.
    private static func noDialog(_ tab: Tab) throws {
        if PageDialogSheets.showing(tabID: tab.id), let note = waiting(tab) { throw ControlError.refused(note) }
    }

    /// A picture or PDF from WebKit, which never answers if a dialog opens meanwhile.
    static func rendered<T: Sendable>(timeout: Double = 30, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        try await first(timeout: timeout, late: { .failure(busy) }) { finish in
            Task { @MainActor in
                do { finish(.success(try await work())) } catch { finish(.failure(error)) }
            }
        }
    }

    private static func screenshot(_ r: ControlRequest) async throws -> Any? {
        let (web, tab) = try page(r)
        try noDialog(tab)
        var image: NSImage?
        var cut: CGImage?
        if r.bool("full") {
            try onWeb(web)
            image = try await rendered { try await PageCapture.fullPage(in: web) }
        } else {
            let configuration = WKSnapshotConfiguration()
            if let selector = r.string("selector") {
                let point = try await js(web, "return V.center(sel)", ["sel": try resolve(selector, tab)]) as? [String: Any]
                guard let box = point?["box"] as? [Double], box.count == 4 else { throw ControlError("page_error", "no box") }
                let zoom = web.pageZoom
                configuration.rect = CGRect(x: box[0] * zoom, y: box[1] * zoom, width: box[2] * zoom, height: box[3] * zoom)
                if configuration.rect.height > web.bounds.height || configuration.rect.width > web.bounds.width {
                    cut = try await cutOut(resolve(selector, tab), of: web)
                }
            }
            configuration.afterScreenUpdates = true
            try onWeb(web)
            if cut == nil { image = try await rendered { try await web.takeSnapshot(configuration: configuration) } }
        }
        try onWeb(web)   // the tab may have moved on while the picture was taken
        guard let cg = cut ?? image?.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
            throw ControlError("failed", "could not encode the screenshot")
        }
        return ["png": png.base64EncodedString(), "width": cg.width, "height": cg.height]
    }

    /// An element bigger than the web view, out of a picture of the whole page: WebKit draws a
    /// view's picture only as far as it is on screen. Nil when the page is too long for one.
    private static func cutOut(_ selector: [String: Any], of web: WKWebView) async throws -> CGImage? {
        try onWeb(web)
        let whole = try? await rendered { try await PageCapture.fullPage(in: web) }
        try Task.checkCancellation()
        guard let whole, let drawn = whole.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let box = try await js(web, """
                const b = V.find(sel).getBoundingClientRect(), v = visualViewport;
                return [b.left + v.pageLeft - v.offsetLeft, b.top + v.pageTop - v.offsetTop, b.width, b.height];
                """, ["sel": selector]) as? [Double], box.count == 4 else { return nil }
        let x = CGFloat(drawn.width) / whole.size.width * web.pageZoom, y = CGFloat(drawn.height) / whole.size.height * web.pageZoom
        return drawn.cropping(to: CGRect(x: box[0] * x, y: box[1] * y, width: box[2] * x, height: box[3] * y))
    }

    // MARK: Native input

    /// Where `selector`'s middle is, in the web view's window, scrolled into view first, and
    /// the document it was found in.
    /// The person watching sees it pointed at (`show`), as `verb` and its name. A press waits
    /// for the pointer to land, or the page could change before they saw what was pressed,
    /// then looks again, as the element may have moved meanwhile.
    private static func center(_ selector: [String: Any], _ web: WKWebView, _ verb: String,
                               presses: Bool = true) async throws -> (NSPoint, String) {
        await mounted(web)
        func locate() async throws -> [String: Any]? { try await js(web, "return V.center(sel)", ["sel": selector]) as? [String: Any] }
        var found = try await locate()
        if presses, let first = found, web.window?.isVisible == true, !Motion.reduced {
            show(first, web, verb)
            try await Task.sleep(for: .seconds(AgentControlActivity.glide))
            found = try await locate()
            // Another page may have come in meanwhile, with an element that matches too.
            try sameDocument(first["doc"] as? String, found?["doc"] as? String ?? "")
        }
        guard let point = found,
              let line = point["line"] as? [Double], line.count == 4,
              let doc = point["doc"] as? String else {
            throw ControlError("page_error", "no position for that element")
        }
        show(point, web, verb, pressed: presses)
        let zoom = web.pageZoom, x = (line[0] + line[2] / 2) * zoom, y = (line[1] + line[3] / 2) * zoom
        return (web.convert(NSPoint(x: x, y: web.isFlipped ? y : web.bounds.height - y), to: nil), doc)
    }

    /// Points at an element that is about to be used without a click.
    private static func aim(_ selector: [String: Any], _ web: WKWebView, _ verb: String) async throws {
        if let found = try await js(web, "return V.aim(sel)", ["sel": selector]) as? [String: Any] {
            show(found, web, verb)
        }
    }

    /// The step in the pill, and the pointer and outline over the page.
    private static func show(_ found: [String: Any], _ web: WKWebView, _ verb: String, pressed: Bool = false) {
        let activity = AgentControlActivity.shared
        activity.beginStep(ControlStep.text(verb, found["name"] as? String ?? ""), for: ControlStep.request)
        guard let tab = (web as? LinkContextWebView)?.navigationOwner, let line = found["line"] as? [Double], line.count == 4 else { return }
        let zoom = web.pageZoom
        activity.point(at: CGRect(x: line[0] * zoom, y: line[1] * zoom, width: line[2] * zoom, height: line[3] * zoom),
                       in: tab.id, pressed: pressed)
    }

    /// Native events reach the page's process a moment after they are sent, so the next
    /// command could otherwise read the page from before them. Waits (up to a second) for the
    /// page to see a `type` event, or for the document to go, as a click on a link makes it.
    ///
    /// `located` is the document the target was found in. Nothing is sent until the page says
    /// that document is still showing, or, without one, that it answers at all; a slow page
    /// gets a second, longer try. Returns the document the event went to.
    @discardableResult
    private static func delivered(_ type: String, _ web: WKWebView, in located: String? = nil,
                                  _ send: () throws -> Void) async throws -> String {
        func seen(_ timeout: Double) async throws -> (String, Int) {
            guard let r = try await js(web, "return [V.doc, V.count(type)]", ["type": type], timeout: timeout) as? [Any],
                  r.count == 2, let doc = r[0] as? String, let n = r[1] as? Int else { throw busy }
            return (doc, n)
        }
        let before: (String, Int)
        if let quick = try? await seen(0.5) { before = quick } else { before = try await seen(3) }
        try Task.checkCancellation()
        try sameDocument(located, before.0)
        try send()
        for _ in 0..<40 {
            guard let now = try? await seen(0.5) else { break }
            if now.0 != before.0 || now.1 > before.1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        return before.0
    }

    /// Refuses input for a document that is no longer the one showing.
    nonisolated static func sameDocument(_ located: String?, _ showing: String) throws {
        guard let located, located != showing else { return }
        throw ControlError("stale_ref", "the page changed before the input was sent, so nothing was sent; run `vane browse snapshot` again")
    }

    /// A tab just opened or activated reaches its window a moment later.
    private static func mounted(_ web: WKWebView) async {
        for _ in 0..<40 where web.window == nil && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// A view outside a window takes no events: only a tab that is showing can be clicked.
    /// One being shared from behind another tab has a window, but is not showing (`isOutOfSight`).
    private static func window(of web: WKWebView) throws -> NSWindow {
        guard let window = web.window, !web.isOutOfSight else {
            throw ControlError.refused("that tab isn't showing; `vane activate` it first")
        }
        try onWeb(web)
        return window
    }

    private static func click(_ web: WKWebView, at point: NSPoint, count: Int, right: Bool) throws {
        let window = try window(of: web)
        if window.firstResponder === window { window.makeFirstResponder(web) }
        for n in 1...count {
            try mouse(right ? .rightMouseDown : .leftMouseDown, web, at: point, count: n)
            try mouse(right ? .rightMouseUp : .leftMouseUp, web, at: point, count: n)
        }
    }

    private static func mouse(_ type: NSEvent.EventType, _ web: WKWebView, at point: NSPoint, count: Int) throws {
        let window = try window(of: web)
        eventNumber += 1
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: eventNumber,
                                             clickCount: count, pressure: type == .leftMouseDown || type == .rightMouseDown ? 1 : 0) else {
            throw ControlError("failed", "could not make the mouse event")
        }
        switch type {
        case .leftMouseDown: web.mouseDown(with: event)
        case .leftMouseUp: web.mouseUp(with: event)
        case .rightMouseDown: web.rightMouseDown(with: event)
        case .rightMouseUp: web.rightMouseUp(with: event)
        default: web.mouseMoved(with: event)
        }
    }

    /// Text arrives as typing does: through the web view's input client, into whatever the
    /// page has focused.
    private static func insert(_ text: String, _ web: WKWebView) throws {
        let window = try window(of: web)
        if window.firstResponder !== web { window.makeFirstResponder(web) }
        if let client = web as? NSTextInputClient {
            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        } else {
            web.insertText(text)
        }
    }

    /// `Enter`, `a`, `?`, `Control+a`, `Meta+Shift+K`: DOM key names or the character typed on
    /// a US keyboard, after `+`-joined modifiers.
    struct KeyPress {
        let keyCode: UInt16
        let flags: NSEvent.ModifierFlags
        let characters: String
        /// What the Edit menu does with this shortcut. Never Copy, Cut or Paste: the clipboard is the user's.
        let command: String?

        private static let codes: [Character: String] = [
            "`": "Backquote", "-": "Minus", "=": "Equal", "[": "BracketLeft", "]": "BracketRight", "\\": "Backslash",
            ";": "Semicolon", "'": "Quote", ",": "Comma", ".": "Period", "/": "Slash", " ": "Space"
        ]
        private static let shifted = Dictionary(uniqueKeysWithValues: zip("`1234567890-=[]\\;',./", "~!@#$%^&*()_+{}|:\"<>?"))

        init(_ spec: String) throws {
            // `Control++` is the plus key too.
            let plus = spec == "+" || spec.hasSuffix("++")
            var parts = (plus ? String(spec.dropLast()) : spec).split(separator: "+").map(String.init)
            guard let key = plus ? "+" : parts.popLast() else { throw ControlError.bad("press takes a key, e.g. Enter or Control+a") }
            var flags: NSEvent.ModifierFlags = []
            for modifier in parts {
                switch modifier.lowercased() {
                case "shift": flags.insert(.shift)
                case "control", "ctrl": flags.insert(.control)
                case "alt", "option": flags.insert(.option)
                case "meta", "cmd", "command": flags.insert(.command)
                default: throw ControlError.bad("unknown modifier \(modifier)")
                }
            }
            // `A` alone is the capital; `Control+A` is the key, as with any shortcut.
            if parts.isEmpty, key.count == 1, key != key.lowercased() { flags.insert(.shift) }
            // The character on the key: `/` for `/`, `?`, and `Slash`.
            var typed = key.count == 1 ? key.lowercased().first
                : Self.codes.first { $0.value.lowercased() == key.lowercased() }?.key
                ?? key.wholeMatch(of: /(?:Key([A-Z])|Digit([0-9]))/).flatMap { ($0.1 ?? $0.2)?.lowercased().first }
            if let base = Self.shifted.first(where: { $0.value == typed })?.key { typed = base; flags.insert(.shift) }
            let code = typed.map { Self.codes[$0] ?? ($0.isNumber ? "Digit" : "Key") + $0.uppercased() } ?? key
            guard let keyCode = ExtensionDebuggerAPI.keyCodes[code] else { throw ControlError.bad("unknown key \(key)") }
            if let typed {
                characters = flags.contains(.shift) ? Self.shifted[typed].map(String.init) ?? typed.uppercased() : String(typed)
            } else {
                let special = ExtensionDebuggerAPI.functionCharacters[code] ?? 0
                characters = UnicodeScalar(special).map { String(Character($0)) } ?? ""
                if special >= 0xF700 { flags.insert(.function) }
            }
            command = switch (flags, typed) {
            case (.command, "a"): "selectAll:"
            case (.command, "z"): "undo:"
            case ([.command, .shift], "z"): "redo:"
            default: nil
            }
            self.keyCode = keyCode
            self.flags = flags
        }
    }

    static func press(_ key: KeyPress, _ web: WKWebView) async throws {
        let watched = key.command == nil ? nil : (try? await js(web, "V.watchKey(); return V.doc", timeout: 0.5)) as? String
        let doc = try await delivered("keyup", web, in: watched) { try send(key, web) }
        // AppKit turns these into commands in its menus, which a synthesized key never reaches.
        guard let command = key.command, (try? await js(web, "return V.doc === doc ? V.keyTaken() : null", ["doc": doc], timeout: 0.5)) as? Bool == false else { return }
        let selector = NSSelectorFromString(command)
        if web.responds(to: selector) { web.perform(selector, with: nil) }
        else if command == "undo:" { web.undoManager?.undo() }
        else { web.undoManager?.redo() }
    }

    private static func send(_ key: KeyPress, _ web: WKWebView) throws {
        let window = try window(of: web)
        if window.firstResponder !== web { window.makeFirstResponder(web) }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: key.flags,
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: key.characters, charactersIgnoringModifiers: key.characters,
                                               isARepeat: false, keyCode: key.keyCode) else {
                throw ControlError("failed", "could not make the key event")
            }
            // A key the page leaves alone comes back through the application, which drops it
            // short of Vane's own shortcuts: `press Meta+w` can't close the tab, nor Meta+q quit.
            if type == .keyDown { ExtensionDebuggerAPI.markSynthesized(event); web.keyDown(with: event) }
            else { web.keyUp(with: event) }
        }
    }
}
