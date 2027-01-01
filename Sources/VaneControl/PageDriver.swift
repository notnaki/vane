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
    /// Where an agent's own scripts run (`eval`, `wait --fn`): apart from Vane's, since one that
    /// changes the page runs the page's code, which could get from there into the world it came from.
    private static let scripts = WKContentWorld.world(name: "vane-control-eval")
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
        // A page that shows a dialog runs nothing until it is answered: these get by without it.
        let asks = !["browse.dialog", "browse.url", "browse.title"].contains(method.name) && !method.name.hasPrefix("browse.record")
        return Method(name: method.name, summary: method.summary, method.touch) { r in
            do {
                if asks, let (tab, _) = try? target(r) { try noDialog(tab) }
                guard acts else { return try await method.run(r) }
                if navigates, let (tab, _) = try? target(r) { AutoDownloads.note(commandIn: tab.existingWeb?.window) }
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
            try toWeb((web as? LinkContextWebView)?.steps.target(back: true, in: web.backForwardList), "before")
            _ = web.goBack(); return nil
        },
        Method(name: "browse.forward", summary: "", .acts) { r in
            let web = try web(r)
            try toWeb((web as? LinkContextWebView)?.steps.target(back: false, in: web.backForwardList), "after")
            _ = web.goForward(); return nil
        },
        Method(name: "browse.reload", summary: "", .acts) { r in
            let web = try web(r)
            guard web.url != nil else { throw ControlError.refused("this tab has no page to reload; `vane browse open URL` opens one") }
            _ = web.reload(); return nil
        },
        Method(name: "browse.url", summary: "", .reads) { r in try web(r).url?.absoluteString ?? "" },
        Method(name: "browse.title", summary: "", .reads) { r in try web(r).title ?? "" },
        Method(name: "browse.wait", summary: "load | idle | url GLOB | text T | selector S | fn JS [pageWorld], [gone] [timeout s]", .reads) { r in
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
            let text = try await js(web, "return document.body ? document.body.innerText : ''") as? String ?? ""
            return try await pdfText(web, unless: text) ?? text
        },
        Method(name: "browse.read", summary: "main content as Markdown (Reader's extraction, else main's text) [urls]", .reads) { r in
            let (web, tab) = try page(r)
            if let waiting = waiting(tab) { throw ControlError.refused(waiting) }
            let title = web.title ?? ""
            try onWeb(web)
            let extracted = try await extract(web)
            try onWeb(web)   // the tab may have moved on while it was read
            let words = (try? await js(web, "return (document.body?.innerText.match(/\\S+/g) || []).length", timeout: 5)) as? Int ?? 0
            // What is left out is said: a part of the page can look like all of it.
            func part(_ printed: Int) -> String {
                printed * 10 >= words * 7 ? "" : "\n\n(the main part, about \(printed) of the page's \(words) words; `vane browse text` prints all of it)"
            }
            if let article = extracted, Reader.isEnough(words: article.words) {
                return ControlMarkdown.render(title: article.title.isEmpty ? title : article.title, nodes: article.nodes,
                                              page: web.url, fullURLs: r.bool("urls")) + part(article.words)
            }
            let text = try await js(web, "return (document.querySelector('main, [role=main], article') || document.body)?.innerText || ''",
                                    timeout: 5) as? String ?? ""
            if let pdf = try await pdfText(web, unless: text) { return pdf }
            // Plain page text, escaped like Reader's: it must not read as headings or links.
            let body = ControlMarkdown.escapeLines(ControlMarkdown.plainText(text.trimmingCharacters(in: .whitespacesAndNewlines)))
            return (title.isEmpty ? "" : ControlMarkdown.heading(title) + "\n\n") + body + part(text.split(whereSeparator: \.isWhitespace).count)
        },
        Method(name: "browse.get", summary: "what (attr|value|html|box), selector, [name]", .reads) { r in
            let (web, tab) = try page(r)
            return try await js(web, """
                const el = V.find(sel);
                if (what !== 'box' && V.secret(el)) throw new Error('that is a password field; its value is not read');
                switch (what) {
                  // An address whole, as `open` takes it, not as the page wrote it.
                  case 'attr': return el.hasAttribute(name) && ['href', 'src', 'action'].includes(name) && typeof el[name] === 'string' ? el[name] : el.getAttribute(name);
                  case 'value': return 'value' in el || el.isContentEditable ? V.text(el) : null;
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
            return try lines(try await js(web, "return V.list(V.findAll(sel))", ["sel": selector]), tab: tab, urls: r.bool("urls"))
        },
        Method(name: "browse.screenshot", summary: "[full] [selector] → base64 png", .reads) { r in
            try await screenshot(r)
        },
        Method(name: "browse.pdf", summary: "→ base64 pdf", .reads) { r in
            let (web, tab) = try page(r)
            try onWeb(web)
            let data = try await rendered { try await web.pdf() }
            try onWeb(web)
            return ["pdf": data.base64EncodedString()]
        },
        // Actions
        Method(name: "browse.click", summary: "selector and/or x y, [double] [right]", .acts) { r in
            let (web, tab) = try page(r)
            let right = r.bool("right"), at = point(r, "x", "y")
            let selector = try at != nil && r.string("selector") == nil ? nil : resolve(r.require("selector"), tab)
            // A <select>'s native menu would wait for a person: focus it and say how to pick.
            // A list box (multiple, or size over 1) has no menu and is clicked as it is.
            if !right, at == nil, let selector, let options = try await js(web, """
                const el = V.find(sel);
                if (el.localName !== 'select' || el.multiple || el.size > 1) return null;
                el.focus();
                return [...el.options].slice(0, 20).map(o => o.label.trim() || o.value);
                """, ["sel": selector]) as? [String] {
                return "focused the <select> instead of opening its menu; pick with `vane browse select SEL VALUE…` (options: "
                    + options.map(quoted).joined(separator: ", ") + ")"
            }
            let spot = try await center(selector, web, right ? "Right-clicking" : "Clicking", at: at)
            // So would that of one in the middle of something else, or at the point.
            if spot.menu, !right {
                throw ControlError.refused("a drop-down is there, and its menu would wait for a person; pick with `vane browse select SEL VALUE…`")
            }
            // The page still gets its contextmenu event; Vane's native menu doesn't open.
            let menus = right ? web as? LinkContextWebView : nil
            // Once the click is in, the user's own next right click opens its menu again.
            defer { menus?.suppressMenusUntil = 0 }
            let (_, seen) = try await delivered(right ? "contextmenu" : "click", web, in: spot.doc, unseen: spot.frame) {
                menus?.suppressMenusUntil = .infinity
                try click(web, at: spot.point, count: r.bool("double") ? 2 : 1, right: right)
            }
            if let over = spot.over { note(web, "the click \(over)") }
            else if !seen { note(web, "Vane didn't see the click arrive; the page may have taken it all the same, so look before clicking again") }
            return nil
        },
        Method(name: "browse.hover", summary: "selector", .acts) { r in
            let (web, tab) = try page(r)
            let spot = try await center(resolve(r.require("selector"), tab), web, "Hovering over", presses: false)
            let (_, seen) = try await delivered("mousemove", web, in: spot.doc, unseen: spot.frame) { try hover(web, at: spot.point) }
            if !seen { note(web, "Vane didn't see the pointer arrive there") }
            return nil
        },
        Method(name: "browse.focus", summary: "selector", .acts) { r in
            let (web, tab) = try page(r)
            let selector = try resolve(r.require("selector"), tab)
            try await aim(selector, web, "Selecting")
            await mounted(web)
            let window = try window(of: web)
            if window.firstResponder !== web { window.makeFirstResponder(web) }
            _ = try await js(web, """
                let el = V.find(sel);
                el = el.control || el;
                el.focus();
                if (V.active() !== el) throw new Error('that element takes no focus');
                """, ["sel": selector])
            return nil
        },
        Method(name: "browse.drag", summary: "selector, to SELECTOR | dx dy", .acts) { r in
            let (web, tab) = try page(r)
            let by = point(r, "dx", "dy"), to = try r.string("to").map { try resolve($0, tab) }
            guard to != nil || by != nil else { throw ControlError.bad("drag takes where to: another selector, or dx and dy") }
            try await drag(resolve(r.require("selector"), tab), to: to, by: by ?? .zero, web)
            return nil
        },
        Method(name: "browse.fill", summary: "selector, text (replaces the value) | fields [[selector, text]…]", .acts) { r in
            let (web, tab) = try page(r)
            guard let fields = try r.params["fields"] as? [[String]] ?? r.string("text").map({ [[try r.require("selector"), $0]] }) else {
                throw ControlError.bad("missing parameter text; an empty one clears the field")
            }
            for field in fields {
                guard field.count == 2 else { throw ControlError.bad("fields are [selector, text] pairs") }
                try await fill(resolve(field[0], tab), field[1], web)
            }
            return nil
        },
        Method(name: "browse.type", summary: "selector, text (types at the end)", .acts) { r in
            let (web, tab) = try page(r)
            let selector = try resolve(r.require("selector"), tab)
            let text = try r.require("text")
            try await aim(selector, web, "Typing into")
            let field = try await js(web, "const el = V.field(sel); V.toEnd(el); return V.typing(el);", ["sel": selector]) as? [String: Any]
            try await enter(text, web, field ?? [:], fills: false)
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
            return try await js(web, "return V.select(V.find(sel), values)", ["sel": selector, "values": values])
        },
        Method(name: "browse.check", summary: "selector, [off]", .acts) { r in
            let (web, tab) = try page(r)
            try await check(resolve(r.require("selector"), tab), !r.bool("off"), web)
            return nil
        },
        Method(name: "browse.scroll", summary: "[selector] [dx] [dy] | to (up|down|top|bottom)", .acts) { r in
            let (web, tab) = try page(r)
            let selector = try r.string("selector").map { try resolve($0, tab) }, to = r.string("to")
            guard to.map(["up", "down", "top", "bottom"].contains) ?? true else { throw ControlError.bad("scroll goes up, down, top or bottom") }
            let by = point(r, "dx", "dy") ?? .zero
            return try await js(web, "return V.scroll(sel, dx, dy, to)",
                                ["sel": selector ?? NSNull(), "dx": by.x, "dy": by.y, "to": to ?? NSNull()])
        },
        Method(name: "browse.upload", summary: "[selector], files [{name, fd}] passed open | cancel", .acts) { r in
            try await upload(r)
        },
        Method(name: "browse.dialog", summary: "accept | dismiss, [text]", .acts) { r in
            let (tab, _) = try target(r)
            let accept = try r.require("action") == "accept", text = r.string("text")
            // A click that opens one returns before the sheet is up.
            for _ in 0..<20 {
                try Task.checkCancellation()
                if let web = tab.existingWeb { try onWeb(web) }
                if text != nil, let dialog = PageDialogSheets.question(tabID: tab.id), !dialog.waits, !dialog.takesText {
                    throw ControlError.refused("that dialog takes no text; " + (waiting(tab) ?? ""))
                }
                if PageDialogSheets.answer(tabID: tab.id, accept: accept, text: text) { return nil }
                if let question = tab.openQuestion {
                    guard let answer = accept ? question.accept : question.dismiss else { throw ControlError.refused(waiting(tab) ?? "") }
                    answer()
                    // Up until AppKit has taken the sheet down.
                    for _ in 0..<20 where tab.openQuestion?.sheet === question.sheet { try await Task.sleep(for: .milliseconds(50)) }
                    return nil
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw ControlError.refused(waiting(tab) ?? "nothing is asked in this tab" + (inFront(of: tab).map { "; " + $0 } ?? ""))
        },
        Method(name: "browse.eval", summary: "js, [pageWorld]", .acts) { r in
            try await evaluate(r.require("js"), in: try web(r), world: r.bool("pageWorld") ? .page : scripts)
        },
    ]

    /// Replaces a field's value with `text`, typed as a person would.
    static func fill(_ selector: [String: Any], _ text: String, _ web: WKWebView) async throws {
        try await aim(selector, web, "Typing into")
        // Where typed text goes; no `doc` once the field has its value.
        let field = try await js(web, """
            const el = V.field(sel);
            // These take a value from a picker, not typed text.
            const example = {date: '2026-12-31', time: '09:30', 'datetime-local': '2026-12-31T09:30', month: '2026-12',
                             week: '2026-W52', color: '#ff8800', range: '10'}[el.localName === 'input' ? el.type : ''];
            if (example) {
              const old = el.value, form = {color: /^#[0-9a-f]{6}$/i, range: /^-?[0-9]*[.]?[0-9]+$/}[el.type];
              el.value = text;
              if (text && !(form ? form.test(text) : el.value)) {
                el.value = old;
                throw new Error('a ' + el.type + ' field takes a value like ' + example);
              }
              if (el.value !== old) V.changed(el);
              return null;
            }
            const typing = V.typing(el);
            if (typing.frame) return typing;
            // Typing a long text holds the page up for seconds.
            if ('value' in el && text.length > 2000) {
              el.value = el.maxLength >= 0 ? text.slice(0, el.maxLength) : text;
              V.changed(el);
              return {...typing, set: true};
            }
            if (el.select) el.select();
            else { const range = document.createRange(); range.selectNodeContents(el);
                   const s = getSelection(); s.removeAllRanges(); s.addRange(range); }
            if (!text) { document.execCommand('delete'); if ('value' in el && el.value) { el.value = ''; V.changed(el); } return null; }
            return typing;
            """, ["sel": selector, "text": text]) as? [String: Any]
        if let field { try await enter(field["set"] as? Bool == true ? "" : text, web, field, fills: true, all: text) }
    }

    /// Types `text` into the focused field (`V.typing`) as a person would: its last word key by
    /// key, which is what suggestions and one box per digit go by, and what comes before it at
    /// once. Then says when the field didn't keep it. `all`: the whole text, where part of it
    /// is in the field already.
    private static func enter(_ text: String, _ web: WKWebView, _ field: [String: Any], fills: Bool, all: String? = nil) async throws {
        await mounted(web)
        let doc = field["doc"] as? String, frame = field["frame"] as? Bool == true
        // Letters and digits only: macOS makes typed quotes, dashes and dots into others. And only
        // with a keyboard that types them; an input method (Pinyin, Kana) would compose from the keys.
        let plain = web.inputContext?.selectedKeyboardInputSource?.contains("keylayout") ?? true
        let keys = try plain ? text.reversed().prefix(64).prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }.reversed().map { try KeyPress(String($0)) } : []
        let head = String(text.dropLast(keys.count))
        if !head.isEmpty { try await delivered("input", web, in: doc, unseen: frame) { try insert(head, web) } }
        if !keys.isEmpty {
            try await delivered("keyup", web, in: doc, times: keys.count, unseen: frame) { for key in keys { try send(key, web) } }
        }
        if frame { return }
        let kept: [String: Any]?
        do { kept = try await js(web, "return V.kept(text, fills)", ["text": all ?? text, "fills": fills], timeout: 2, appear: 0) as? [String: Any] }
        catch {
            if (error as? ControlError)?.code == busy.code { note(web, "the page is still busy with the text; read the field before going on") }
            return
        }
        if let error = kept?["error"] as? String { throw ControlError("page_error", error) }
        if let text = kept?["note"] as? String { note(web, text) }
    }

    /// Presses on `selector`, moves and lets go. What the page marks as draggable goes by drag
    /// events of its own, sent by script: macOS would hand that drag to the real pointer.
    // ponytail: no events for an element that only becomes draggable once it is pressed.
    private static func drag(_ selector: [String: Any], to: [String: Any]?, by: CGPoint, _ web: WKWebView) async throws {
        let start = try await center(selector, web, "Dragging")
        guard let way = try await js(web, "return await V.drag(sel, to, dx, dy)", ["sel": selector, "to": to ?? NSNull(), "dx": by.x, "dy": by.y]) as? [String: Any],
              let from = way["from"] as? [Double], let end = way["end"] as? [Double], from.count == 4, end.count == 4 else { return }
        let a = spot(from, web), b = spot(end, web)
        try await delivered("mouseup", web, in: start.doc) {
            _ = try window(of: web)
            _ = try? await web.evaluateJavaScript(ExtensionDebuggerAPI.armDragGuard(true), in: nil, contentWorld: .defaultClient)
            try mouse(.leftMouseDown, web, at: a, count: 1)
            var at = a
            // Whatever happens, Stop too, the button doesn't stay down.
            defer { try? mouse(.leftMouseUp, web, at: at, count: 1) }
            for step in 1...12 {
                try await Task.sleep(for: .milliseconds(16))
                at = NSPoint(x: a.x + (b.x - a.x) * Double(step) / 12, y: a.y + (b.y - a.y) * Double(step) / 12)
                try mouse(.leftMouseDragged, web, at: at, count: 1)
            }
        }
    }

    /// For the agent, with what the action changed.
    private static func note(_ web: WKWebView, _ text: String) {
        if let tab = (web as? LinkContextWebView)?.navigationOwner { AgentControlActivity.shared.note(tab.id, text) }
    }

    private static func point(_ r: ControlRequest, _ x: String, _ y: String) -> CGPoint? {
        guard r.params[x] != nil || r.params[y] != nil else { return nil }
        return CGPoint(x: r.number(x, in: -1e6...1e6) ?? 0, y: r.number(y, in: -1e6...1e6) ?? 0)
    }

    /// Clicks a checkbox that isn't `want` yet, then reads it again.
    static func check(_ selector: [String: Any], _ want: Bool, _ web: WKWebView) async throws {
        // The document to click in, or where the box was when the script has clicked it already;
        // nil when nothing needs doing.
        let found = try await js(web, """
            const el = V.box(sel);
            if (V.ticked(el) === want) return null;
            if ((el.control || el).matches(':disabled')) throw new Error('later: that checkbox is disabled');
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
            let point = try await center(selector, web, verb).point
            // Ticked by the page or the user while the pointer moved: a click would undo it.
            if (try? await js(web, "return V.ticked(V.find(sel))", ["sel": selector], timeout: 0.5, appear: 0)) as? Bool == want { return }
            try await delivered("click", web, in: doc) { try click(web, at: point, count: 1, right: false) }
        } else {
            show(found, web, verb, pressed: true)
        }
        for _ in 0..<20 {
            let now: Bool?
            do { now = try await js(web, "return V.state(V.find(sel))", ["sel": selector], timeout: 5, appear: 0) as? Bool }
            catch {   // the click opened a dialog, left the page or took the box away, unless the page is only busy
                if (error as? ControlError)?.code == busy.code { note(web, "the page is still busy with the click; look at the box before going on") }
                return
            }
            guard let now, now != want else { return }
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
    private static func toWeb(_ item: WKBackForwardListItem?, _ side: String) throws {
        guard let item else { throw ControlError.refused("this tab has no page \(side) this one") }
        guard onWeb(item.url) else { throw ControlError.refused("that history entry isn't a web page") }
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
        size(web)
        return (web, tab)
    }

    /// A tab opened in the background and never shown has no size, so its page lays out to
    /// nothing and can't be pictured. One on its way into a window, which has given it a place
    /// but no size yet, is left alone: the window's size would be added to this one.
    private static func size(_ web: WKWebView) {
        if web.superview == nil, web.frame.isEmpty { web.frame = CGRect(x: 0, y: 0, width: 1280, height: 800) }
    }

    /// The words of a PDF, which WebKit draws without putting them in the page.
    private static func pdfText(_ web: WKWebView, unless text: String) async throws -> String? {
        guard text.allSatisfy(\.isWhitespace), let words = await AskOnPage.pdfText(of: web, most: 1_000_000) else { return nil }
        try onWeb(web)   // the tab may have moved on while it was read
        return words
    }

    // MARK: Script

    /// Runs `body` as an async function in the private world with `V` in scope and
    /// `arguments` as named variables. The value comes back through JSON, so only data does.
    /// An element that isn't there yet is waited for, up to `appear` seconds, as agent-browser
    /// and Playwright do: a click usually reveals what the next command acts on a frame or a
    /// fetch later, and a chained `batch` has no snapshot in between to notice. Every body
    /// looks its element up before acting, so a retry never repeats a side effect. What may be
    /// over in a moment (`later: `) gets a second and a half.
    static func js(_ web: WKWebView, _ body: String, _ arguments: [String: Any] = [:],
                   timeout: Double = 20, appear: Double = 5) async throws -> Any? {
        let source = PageScript.library + "\nreturn __out(await (async () => {\n'use strict';\n" + body + "\n})());"
        let start = Date.now
        while true {
            do {
                return try await call(web, source, arguments, world, timeout: timeout)
            } catch let error as ControlError {
                let later = error.message.hasPrefix("later: ")
                guard later || error.code == "no_element",
                      Date.now.timeIntervalSince(start) < (later ? min(appear, 1.5) : appear) else { throw said(error, web) }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// The page script's own words for an error, as the agent gets them.
    private static func said(_ error: ControlError, _ web: WKWebView) -> ControlError {
        if let text = error.message.without("later: ") {
            return text.without("covered: ").map { ControlError("covered", $0) } ?? ControlError(error.code, text)
        }
        guard let found = error.message.without("ambiguous: ").flatMap({ try? JSONSerialization.jsonObject(with: Data($0.utf8)) }) as? [String: Any] else { return error }
        let tab = (web as? LinkContextWebView)?.navigationOwner
        let list = tab.flatMap { try? lines(found, tab: $0, urls: false) }
        return ControlError("ambiguous", "\(found["what"] as? String ?? "that") matches \(found["total"] as? Int ?? 2) elements; name the one you mean by its ref"
            + (list.map { ":\n" + $0 } ?? ""))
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
        ControlError("busy", "the page didn't answer in time: it is still working, or the script waits for something that never comes")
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
            \(PageScript.out)
            \(source)
            """
        // A dialog that comes up meanwhile stops the script: said at once, not after the timeout.
        let tab = (web as? LinkContextWebView)?.navigationOwner
        var watch: Task<Void, Never>?
        defer { watch?.cancel() }
        let text: String = try await first(timeout: timeout, late: { .failure(busy) }) { finish in
            watch = tab.map { tab in
                Task { @MainActor in
                    while (try? await Task.sleep(for: .milliseconds(100))) != nil {
                        do { try noDialog(tab) } catch { finish(.failure(error)); return }
                    }
                }
            }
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
        return ControlError(text.hasPrefix("no element matches") ? "no_element" : "page_error",
                            text.hasPrefix("SyntaxError") && text.contains("selector") ? text + "; a selector is CSS, text=…, role=button[name=\"…\"], xpath=… or a ref (@e3)" : text)
    }

    /// `vane browse eval`: an expression's value, or a function body's `return`. Compiled by
    /// WebKit as a function body, so no `eval()` and no page CSP is involved.
    static func evaluate(_ source: String, in web: WKWebView, world: WKContentWorld,
                         timeout: Double = 20) async throws -> Any? {
        do { return try await call(web, "return __out(await " + evalBody(source) + ");", [:], world, timeout: timeout) }
        catch let error as ControlError where world != .page && error.message.contains("Can't find variable") {
            throw ControlError(error.code, error.message + "; the page's own variables need --page-world")
        }
    }

    /// The agent's script as an expression if it parses as one, else as statements. Decided
    /// by parsing alone (JavaScriptCore's syntax check runs nothing), so the script runs
    /// once: a SyntaxError it throws at run time is its own, not a reason to run it again.
    ///
    /// The text is parsed on its own first, an expression between brackets as well as
    /// parentheses. Statements answer with the last one when that is an expression, as a
    /// console does: it is cut off where the text before it ends a statement (not inside a
    /// comment, where anything may follow) and it can't go on from the line above.
    nonisolated static func evalBody(_ source: String) throws -> String {
        let context = JSContext()
        context?.setObject(source as NSString, forKeyedSubscript: "source" as NSString)
        let verdict = context?.evaluateScript(#"""
            (() => {
              const AsyncFunction = (async () => {}).constructor;
              const error = body => { try { new AsyncFunction(body); return ''; } catch (e) { return String(e); } };
              const value = body => !error('return (\n' + body + '\n);') && !error('return [\n' + body + '\n];');
              const code = source.replace(/[\s;]+$/, '');
              if (value(source)) return ['(\n' + source + '\n)'];
              const wrong = error(source);
              if (wrong) return [null, wrong];
              if (value(code)) return ['(\n' + code + '\n)'];
              for (let at = code.length - 1, tries = 0; at > 0 && tries < 50; at--) {
                if (code[at] !== ';' && code[at] !== '\n') continue;
                tries++;
                const head = code.slice(0, at + 1), tail = code.slice(at + 1).trim();
                if (!tail || /^(function|class|async\s+function)\b|^\{/.test(tail) || code[at] === '\n' && !/^[\p{L}\p{N}"'`_$!~]/u.test(tail)) continue;
                if (!value(tail) || error(head) || !error(head + '\u0001')) continue;
                return ['{\n' + head + '\nreturn (\n' + tail + '\n);\n}'];
              }
              return ['{\n' + source + '\n}'];
            })()
            """#)?.toArray() ?? []
        guard let body = verdict.first as? String else { throw ControlError("page_error", verdict.last as? String ?? "SyntaxError") }
        return "(async () => " + body + ")()"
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
        return heading(web) + "\n" + tree(try rows(result, tab: tab, urls: r.bool("urls")), trim: !whole)
    }

    private static func heading(_ web: WKWebView) -> String {
        let parts = [web.title, web.url?.absoluteString].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? "(no page yet)" : parts.joined(separator: " — ")
    }

    private static func lines(_ result: Any?, tab: Tab, urls: Bool) throws -> String {
        let rows = try rows(result, tab: tab, urls: urls).rows, total = (result as? [String: Any])?["total"] as? Int ?? rows.count
        return (rows.map(\.line) + (total > rows.count ? ["… \(total - rows.count) more; a longer name or --selector narrows it"] : [])).joined(separator: "\n")
    }

    /// `at`: -1 above the viewport, 0 in it, 1 below. `bare`: the line without what is only there
    /// to tell it from others, which comes and goes with them.
    private typealias Node = (depth: Int, key: Int?, at: Int, line: String, bare: String)
    /// `partial`: the page was too big to go through in time.
    private typealias Rows = (document: String, rows: [Node], partial: Bool)

    /// Snapshot rows, indented by depth: the tree agents read and point at. `trim` keeps a
    /// big page to what is on screen (`ControlSnapshot.trim`) and says how much is left out.
    private static func tree(_ found: Rows, trim: Bool) -> String {
        let rows = found.rows
        guard !rows.isEmpty else { return "(nothing to show; `vane browse text` may have more)" }
        let (keep, above, below) = trim ? ControlSnapshot.trim(rows.map(\.at)) : (Array(rows.indices), 0, 0)
        return ((above > 0 ? ["… \(above) more above (scroll or --all)"] : [])
            + keep.map { String(repeating: "  ", count: rows[$0].depth) + rows[$0].line }
            + (below > 0 ? ["… \(below) more below (scroll or --all)"] : [])
            + (found.partial ? ["… the page is too big to list whole; `vane browse snapshot --selector SEL` lists a part of it"] : [])).joined(separator: "\n")
    }

    /// `- link "Next" [ref=e3] → /next` per node, unindented, with the page's key for those
    /// with a ref. Links are shortened (`ControlSnapshot.shortURL`) unless `urls`.
    private static func rows(_ result: Any?, tab: Tab, urls: Bool) throws -> Rows {
        guard let result = result as? [String: Any], let document = result["doc"] as? String,
              let nodes = result["nodes"] as? [[String: Any]] else { throw ControlError("page_error", "unreadable snapshot") }
        var table = refs[tab.id] ?? ControlRefs()
        let keyed = nodes.compactMap { $0["key"] as? Int }
        let numbers = Dictionary(zip(keyed, table.assign(document: document, keys: keyed)), uniquingKeysWith: { a, _ in a })
        refs[tab.id] = table
        return (document, nodes.map { node in
            var line = "- " + (node["role"] as? String ?? "text").filter(\.isLetter)
            if let name = node["name"] as? String, !name.isEmpty { line += " " + quoted(name) }
            if let level = node["level"] as? Int, level > 0 { line += " [level=\(level)]" }
            if let checked = node["checked"] as? Bool { line += checked ? " [checked]" : " [unchecked]" }
            if node["disabled"] as? Bool == true { line += " [disabled]" }
            if let open = node["expanded"] as? Bool { line += open ? " [expanded]" : " [collapsed]" }
            if node["selected"] as? Bool == true { line += " [selected]" }
            if node["filled"] as? Bool == true { line += " [filled]" }
            if let value = node["value"] as? String, !value.isEmpty { line += " value=" + quoted(value) }
            if let hint = node["hint"] as? String, !hint.isEmpty { line += " hint=" + quoted(hint) }
            if let key = node["key"] as? Int, let ref = numbers[key] { line += " [ref=e\(ref)]" }
            let url = (node["url"] as? String).flatMap(ControlSnapshot.safeURL).map {
                " → " + (urls ? $0 : ControlSnapshot.shortURL($0, page: tab.existingWeb?.url))
            } ?? ""
            let place = (node["in"] as? String).map { " in " + quoted($0) } ?? ""
            return (node["depth"] as? Int ?? 0, node["key"] as? Int, node["at"] as? Int ?? 0, line + place + url, line + url)
        }, result["partial"] as? Bool ?? false)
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
        let partial: Bool
        /// What the page says now and didn't before the action, and the fields its form check turned down.
        let news: [String]
        let invalid: [String]
        /// What the page's own script failed with.
        let threw: [String]
    }

    /// Which of the two looks at the page round an action this is.
    private enum Look: String { case before, after }

    /// The last look at each tab, for an action taken while the page can't be read (a page
    /// dialog runs no script until it is answered).
    private static var captures: [UUID: Capture] = [:]
    static func forget(tab: UUID) { refs[tab] = nil; captures[tab] = nil }

    /// Every interactive element, so a change anywhere on the page shows; `tree` is trimmed
    /// to the viewport unless the request says `all`. The look `before` starts counting DOM
    /// changes for `settle`.
    private static func capture(_ tab: Tab, _ r: ControlRequest, _ look: Look? = nil) async -> Capture? {
        guard let web = tab.existingWeb,
              let result = try? await js(web, (look == .before ? "V.mutations(); " : "") + """
                return {...V.snapshot(document.body || document.documentElement, true, 0, look), invalid: look ? V.invalid() : [], threw: look ? V.failures() : []};
                """, ["look": look?.rawValue ?? NSNull()], timeout: 4, appear: 0) as? [String: Any],
              let found = try? rows(result, tab: tab, urls: r.bool("urls")) else { return nil }
        let capture = Capture(document: found.document, url: web.url?.absoluteString ?? "", heading: heading(web),
                              rows: found.rows.compactMap { node in node.key.map { ControlChanges.Row(key: $0, line: node.line, bare: node.bare) } },
                              tree: tree(found, trim: !r.bool("all")), partial: found.partial,
                              news: result["news"] as? [String] ?? [], invalid: result["invalid"] as? [String] ?? [],
                              threw: result["threw"] as? [String] ?? [])
        captures[tab.id] = capture
        return capture
    }

    /// Runs an action, waits for the page to settle and answers with what changed: among its
    /// interactive elements, and what it says now. So an agent needs no `wait` and `snapshot`
    /// after every step. A new page, a new url or a change too big to list prints the page
    /// instead; so does `scroll`, whose point is what is now on screen. `noSnapshot` answers
    /// with the command's own value, and a note only when there is one.
    private static func acting(_ r: ControlRequest, _ method: String, navigates: Bool,
                               _ action: () async throws -> Any?) async throws -> Any? {
        let (tab, _) = try target(r)
        let activity = AgentControlActivity.shared
        guard !r.bool("noSnapshot") else {
            let value = try await action(), notes = activity.takeNotes(tab.id)
            return notes.isEmpty ? value : ["text": notes.joined(separator: "\n"), "notes": notes, "result": value ?? NSNull()] as [String: Any]
        }
        let downloads = Set(Downloads.manager(for: tab.profileID).items.map(\.id))
        let tabs = Set(ControlMethods.everyTab().map(\.tab.id))
        let before = waiting(tab) != nil ? captures[tab.id] : await capture(tab, r, .before)
        // `capture` can't throw, so a Stop during it is noticed here, before the action.
        try Task.checkCancellation()
        let was = Busy(tab.existingWeb), value: Any?
        do { value = try await action() } catch {
            if let web = tab.existingWeb { unwatch(web) }
            _ = activity.takeNotes(tab.id)   // about a step that wasn't taken
            throw error
        }
        guard let web = tab.existingWeb else { return tab.tornDown ? ["text": "the tab closed"] as [String: Any] : value }
        var out: [String: Any] = [:], text: String, said: [String] = [], page = false
        if let value, !(value is NSNull) { out["result"] = value }
        let (asked, working) = try await settle(web, tab, navigates: navigates, since: was)
        if let asked {
            text = asked
        } else if let after = await capture(tab, r, .after) {
            let changes = before.map { ControlChanges.diff(before: $0.rows, after: after.rows, partial: $0.partial || after.partial) } ?? []
            let navigated = before.map { $0.document != after.document } ?? navigates
            // The address was a file's, or answered with nothing: the page never left.
            if navigates, !navigated, before?.url == after.url, !web.isLoading { try await fileStarted(web, tab, since: downloads) }
            if web.isLoading, let before, before.document == after.document, navigates || tab.currentURL != web.url {
                // The wait ran out first: the address is the new page's, but all that shows is still the old one.
                text = "still loading; the page before is showing until then (`vane browse wait` waits for the new one)"
            } else if navigated || before == nil || method == "browse.scroll"
                || ControlChanges.printsPage(changes, urlChanged: before?.url != after.url) {
                if navigated {
                    if navigates, tab.showsFailure { throw failed(tab, after) }
                    said += arrival(tab, web)
                }
                page = true
                text = (navigated ? "navigated to " : "") + after.heading + "\n" + after.tree
                out["url"] = after.url
                out["title"] = web.title ?? ""
                if navigated { out["navigated"] = true }
            } else {
                let most = 8, news = after.news
                text = ControlChanges.text(changes, news: news.prefix(most).map { "text " + quoted($0) }
                    + (news.count > most ? ["\(news.count - most) more pieces of text (`vane browse text`)"] : []),
                    partial: after.partial || before?.partial == true)
                out["changes"] = changes.map { ["change": $0.kind.rawValue, "line": $0.row.line] }
                    + news.map { ["change": ControlChanges.Kind.added.rawValue, "line": "text " + quoted($0)] }
            }
            said += after.invalid + after.threw.map { "the page's script failed: " + quoted($0) }
        } else {
            text = "ok (the page didn't answer in time; `vane browse snapshot -i` looks again)"
        }
        if working { said.append("the page is still working on it; `vane browse wait --idle` waits") }
        if tab.tornDown { text = "the tab closed" }
        // Not one the person or another agent opened meanwhile. A tab with no page yet was only
        // restored, as when the user switches Space.
        let opened = ControlMethods.everyTab().filter { !tabs.contains($0.tab.id) && $0.tab.existingWeb != nil && $0.tab.wasOpened(by: tab) }.map { found in
            // What came up in front is where a person would go on, and so does the agent.
            let front = ControlMethods.popup(found.tab) != nil || found.store.active === found.tab
            if front { ControlTabs.hold(found.tab, for: r.agent) }
            return "opened \(ControlMethods.label(tab: found.tab))" + (ControlMethods.popup(found.tab) == nil ? "" : ", a pop-up window")
                + (front && r.agent != nil ? "; commands go there now (--tab \(ControlMethods.label(tab: tab)) is the one before)" : "")
        }
        let notes = said + opened + (await notes(tab, web, downloads: downloads, selector: try? r.string("selector").map { try resolve($0, tab) }))
        // Before a page, whose end may be cut.
        out["text"] = (page ? notes + [text] : [text] + notes).joined(separator: "\n")
        if !notes.isEmpty { out["notes"] = notes }
        return out
    }

    /// What a new page's answer says about it that its own text may not.
    private static func arrival(_ tab: Tab, _ web: WKWebView) -> [String] {
        var notes: [String] = []
        if tab.showsFailure { notes.append("that page didn't load") }
        else if let status = tab.httpStatus, status >= 400 { notes.append("the server answered with HTTP \(status)") }
        if (web.title ?? "").firstMatch(of: /(?i)just a moment|attention required|are you (a )?(robot|human)|security check|checking your browser|verify(ing)? you are/) != nil {
            notes.append("this looks like the site's check for robots, not its page; it may pass by itself (`vane browse wait --idle`), else only the person can pass it")
        }
        return notes
    }

    /// Vane's own page came up instead of the site's.
    private static func failed(_ tab: Tab, _ page: Capture) -> ControlError {
        var error = ControlError("load_failed", "\(ControlMethods.label(tab: tab)) couldn't load that page: \(page.heading)")
        error.snapshot = page.tree
        return error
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
        return try await settle(web, tab, navigates: true, since: Busy(nil)).asked
    }

    /// `vane open`: the tab's id and, once it has loaded, its interactive snapshot. Always
    /// the same shape: `tab` and `text`, with `title` and `url` once the page answered.
    static func opened(_ tab: Tab, _ r: ControlRequest, loading: Bool = true, notes known: [String] = []) async throws -> Any {
        try Task.checkCancellation()
        ControlTabs.hold(tab, for: r.agent)     // also one that fails to load, so `reload` means it
        // The tab `open` made or reused: its row shows the agent is using it, like any `--tab`.
        AgentControlActivity.shared.mark(tab, acting: false)
        let id = ControlMethods.label(tab: tab)
        func answer(_ notes: [String], _ more: [String: Any] = [:]) -> [String: Any] {
            (notes.isEmpty ? more : more.merging(["notes": notes]) { $1 })
                .merging(["tab": id, "text": ([id] + notes + [more["text"] as? String].compactMap { $0 }).joined(separator: "\n")]) { $1 }
        }
        guard !r.bool("noSnapshot"), let web = tab.existingWeb else { return answer(known) }
        size(web)
        let downloads = Set(Downloads.manager(for: tab.profileID).items.map(\.id))
        let (asked, working) = try await settle(web, tab, navigates: loading, since: Busy(nil))
        if tab.tornDown || web.url == nil {
            // A file's address: the tab gets no page, and closes by itself.
            try await fileStarted(web, tab, since: downloads)
            let files = await notes(tab, web, downloads: downloads, selector: nil)
            let why = tab.tornDown ? (files.isEmpty ? "the tab closed" : "that address is a file, not a page, so its tab closed")
                : asked ?? (["no page came from that address"] + [inFront(of: tab)].compactMap { $0 }).joined(separator: "; ")
            return answer(known + [why] + files)
        }
        if let asked { return answer(known + [asked]) }
        guard let after = await capture(tab, r) else {
            return answer(known + ["the page didn't answer in time; `vane browse snapshot -i` looks again"])
        }
        if tab.showsFailure { throw failed(tab, after) }
        let rest = web.isLoading || working ? ["still loading; `vane browse wait\(working ? " --idle" : "")` waits for the rest"] : []
        return answer(known + (loading ? arrival(tab, web) : []) + rest,
                      ["text": after.heading + "\n" + after.tree, "title": web.title ?? "", "url": web.url?.absoluteString ?? ""])
    }

    /// Something only the user can answer, which holds the page or its load until they do.
    /// Only what belongs to this tab: another tab's sheet in the same window is not this page's.
    static func waiting(_ tab: Tab) -> String? {
        if let dialog = PageDialogSheets.question(tabID: tab.id) {
            let says = dialog.title + (dialog.message.isEmpty ? "" : ": " + quoted(dialog.message))
            guard !dialog.waits else {
                return "the page asks \(quoted(dialog.title)), once the question before it in the window is answered" + (inFront(of: tab).map { ": " + $0 } ?? "")
            }
            return "a page dialog is showing: \(says) (\(dialog.buttons.joined(separator: " or "))); answer it with `vane browse dialog accept|dismiss\(dialog.takesText ? " [TEXT]" : "")`"
        }
        if let question = tab.openQuestion {
            return question.accept == nil ? "only the person can say yes: \(quoted(question.text)) is up in the window; `vane browse dialog dismiss` says no"
                : "Vane asks \(quoted(question.text)); answer with `vane browse dialog accept|dismiss`"
        }
        if let question = SitePermissions.waiting(tabID: tab.id) { return "only the person can answer: \(question)" }
        if PagePrinting.waiting.contains(tab.id) { return "only the person can answer: a print panel the page opened in the window" }
        if FileUploads.showing(tabID: tab.id) { return "only the person can answer: a file chooser the page opened in the window" }
        return nil
    }

    /// The question another tab has up in this one's window, which shows no other until then.
    private static func inFront(of tab: Tab) -> String? {
        let all = ControlMethods.everyTab()
        guard let window = tab.existingWeb?.window ?? all.first(where: { $0.tab === tab })?.store.window, window.attachedSheet != nil,
              let other = all.first(where: { $0.tab !== tab && $0.store.window === window && asks($0.tab) }) else { return nil }
        return "\(ControlMethods.label(tab: other.tab)) has a question up in the same window (`vane browse dialog dismiss --tab \(ControlMethods.label(tab: other.tab))`)"
    }
    private static func asks(_ tab: Tab) -> Bool { PageDialogSheets.question(tabID: tab.id).map { !$0.waits } ?? (tab.openQuestion != nil) }

    /// What a page was busy with before an action, which is none of the action's doing.
    private struct Busy {
        var url: URL?, loading = false, requests = false
        @MainActor init(_ web: WKWebView?) {
            guard let web else { return }
            url = web.url; loading = web.isLoading; requests = PageDriver.requests(web)
        }
    }

    /// Whether the page has a request running, its scripts' own too. WebKit keeps count for
    /// Safari's spinner; without it, none.
    private static func requests(_ web: WKWebView) -> Bool {
        let key = "_networkRequestsInProgress"
        return web.responds(to: NSSelectorFromString(key)) && web.value(forKey: key) as? Bool == true
    }

    /// Waits for what an action set off: a navigation's load (up to 10 s) and what its page
    /// builds after that, else a quiet page (`settling`). Something only the user can answer
    /// (`waiting`) ends the wait with `asked`; `working` says the page was still at it. Stop
    /// cancels it.
    private static func settle(_ web: WKWebView, _ tab: Tab, navigates: Bool, since was: Busy) async throws -> (asked: String?, working: Bool) {
        // Whatever ends the wait, the page stops being watched: left on, its observer would
        // cost a user's animated page work on every frame after the agent is gone.
        defer { unwatch(web) }
        return try await settling(web, tab, navigates: navigates, since: was)
    }

    /// Fire and forget, so it still runs after Stop has cancelled the request.
    private static func unwatch(_ web: WKWebView) {
        web.evaluateJavaScript("window[Symbol.for('vane-control')]?.unwatch()", in: nil, in: world) { _ in }
    }

    private static func settling(_ web: WKWebView, _ tab: Tab, navigates: Bool, since was: Busy) async throws -> (asked: String?, working: Bool) {
        let start = Date.now
        func since(_ date: Date) -> Double { Date.now.timeIntervalSince(date) }
        func asks() -> String? { waiting(tab) ?? left(web, tab) }
        // A load that was already going on is not this action's.
        func moving() -> Bool { web.isLoading && (!was.loading || web.url != was.url) }
        if navigates {
            // The load begins a moment after it is asked for.
            while !moving(), web.url == was.url, since(start) < 1 { try await Task.sleep(for: .milliseconds(20)) }
        } else {
            // Quiet: no change for 150 ms, and no request of the action's still out. With nothing at
            // all so far, a little longer: an answer that takes a moment is still to come.
            var last = 0, quiet = start, began = false
            while !moving() {
                if let note = asks() { return (note, false) }
                let now = (try? await js(web, "return V.mutations()", timeout: 0.5, appear: 0)) as? Int ?? last, busy = !was.requests && requests(web)
                if now != last || busy { last = now; quiet = .now; began = true }
                // A page that never stops moving is not waited for; one that waits for its server is.
                if busy ? since(start) >= 3 : since(quiet) >= (began ? 0.15 : 0.6) || since(start) >= 1.5 { return (nil, busy) }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        var loaded: Date?, last = -1, quiet = Date.now
        while since(start) < 10 {
            if let note = asks() { return (note, false) }
            let state = web.isLoading ? nil : (try? await js(web, "return [document.readyState === 'complete' ? 1 : 0, V.mutations()]", timeout: 0.5, appear: 0)) as? [Int]
            if let state, state.count == 2, state[0] == 1 {
                let done = loaded ?? .now, busy = requests(web)
                loaded = done
                if state[1] != last { last = state[1]; quiet = .now }
                // Many pages come up empty and build themselves after their load.
                if !busy, since(quiet) >= 0.3 {
                    let empty = since(done) < 4 ? (try? await js(web, "return V.empty()", timeout: 0.5, appear: 0)) as? Bool ?? false : false
                    if !empty { return (nil, false) }
                }
                if since(done) >= 1.5 || since(quiet) >= 1 {
                    let few = (try? await js(web, "return [...document.querySelectorAll('a[href], button, input')].filter(V.shown).length < 5", timeout: 0.5, appear: 0)) as? Bool ?? true
                    if !few || since(done) >= 4 { return (nil, few && busy) }
                }
            } else { loaded = nil }
            try await Task.sleep(for: .milliseconds(50))
        }
        return (nil, false)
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
        let seconds = r.number("timeout", in: 0...1e12) ?? 10
        guard seconds <= 600 else { throw ControlError.bad("timeout is in seconds, 600 at most") }
        // A connection with a request running is never idle, so a long wait keeps its place to answer.
        let deadline = Date.now.addingTimeInterval(max(0.1, seconds))
        // A page showing a dialog doesn't answer: no check may outlast the wait.
        var left: Double { max(0.1, deadline.timeIntervalSinceNow) }
        func complete() async throws -> Bool {
            guard !web.isLoading else { return false }
            return try await js(web, "return document.readyState", timeout: left) as? String == "complete"
        }
        // Every condition named has to hold at once. Each says what is missing; nil once it holds.
        var checks: [() async throws -> String?] = []
        let gone = r.bool("gone")
        if let glob = r.string("url") {
            // The url changes when the navigation commits, before the new document has loaded:
            // waiting for the url alone handed agents the old page's text.
            checks.append {
                let now = web.url?.absoluteString ?? ""
                guard fnmatch(glob, now, 0) == 0 else { return "the address is still \(now)" }
                return try await complete() ? nil : "the page is still loading"
            }
        }
        if let text = r.string("text") {
            checks.append {
                let there = try await js(web, "return V.says(text)", ["text": text], timeout: left) as? Bool == true
                return there != gone ? nil : "the page \(gone ? "still says" : "doesn't say") \(quoted(text))"
            }
        }
        if let selector = r.string("selector") {
            let sel = try resolve(selector, tab)
            checks.append {
                let found: [Int]
                do {
                    found = try await js(web, "const all = V.findAll(sel); return [all.length, all.filter(V.shown).length]", ["sel": sel], timeout: left) as? [Int] ?? [0, 0]
                } catch let error as ControlError where error.message.hasPrefix("SyntaxError") {
                    throw ControlError.bad("\(selector) isn't a selector the page can read")
                } catch let error as ControlError where gone && error.code == "stale_ref" { return nil }
                guard (found[1] > 0) == gone else { return nil }
                return gone ? "\(selector) is still there" : found[0] > 0 ? "\(selector) is in the page but hidden" : "nothing matches \(selector)"
            }
        }
        if let source = r.string("fn") {
            _ = try evalBody(source)   // one that doesn't parse never comes true
            let world = r.bool("pageWorld") ? WKContentWorld.page : scripts
            checks.append {
                do { return truthy(try await evaluate(source, in: web, world: world, timeout: left)) ? nil : "the script's answer isn't true" }
                catch let error as ControlError where error.code == "page_error" { return "the script failed: " + error.message }
            }
        }
        if r.bool("idle") {
            var since: Date?
            checks.append {
                guard try await complete(), !requests(web) else { since = nil; return "the page still has requests running" }
                let quiet = since ?? .now
                since = quiet
                return Date.now.timeIntervalSince(quiet) >= 0.5 ? nil : "the page only just went quiet"
            }
        }
        if checks.isEmpty { checks.append { try await complete() ? nil : "the page is still loading" } }
        let this = ControlRequest(id: r.id, method: r.method, params: ["tab": ControlMethods.label(tab: tab)])
        var missing = ""
        while true {
            // Looked up again: the tab may have closed, gone to sleep or been locked away since.
            _ = try page(this)
            try onWeb(web)
            // A page mid-navigation throws; that is not yet, not a failure. A selector that can't be
            // read, a ref whose page or element is gone, or a page that asks something never will be.
            do {
                var open: String?
                for check in checks where open == nil { open = try await check() }
                guard let open else { return nil }
                missing = open
            } catch let error as ControlError {
                if ["bad_request", "stale_ref", "dialog"].contains(error.code) { throw error }
                missing = error.message
            }
            guard Date.now < deadline else {
                throw ControlError("timeout", "wait timed out after \(seconds.formatted(.number.locale(Locale(identifier: "en_US")).grouping(.never))) s" + (missing.isEmpty ? "" : ": " + missing))
            }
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

    /// The page runs and draws nothing until its dialog is answered. Other questions don't hold it.
    private static func noDialog(_ tab: Tab) throws {
        if PageDialogSheets.showing(tabID: tab.id), let note = waiting(tab) { throw ControlError("dialog", note) }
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

    /// Where an action goes: in the web view's window, the document it was found in, whether that
    /// is a frame, whose events its page never sees, how a click there differs from one
    /// on the element, and whether a drop-down's native menu would open.
    private typealias Spot = (point: NSPoint, doc: String, frame: Bool, over: String?, menu: Bool)

    /// The middle of `selector`, or `at` from its corner, scrolled into view first; without one,
    /// `at` on the page as it shows.
    /// The person watching sees it pointed at (`show`), as `verb` and its name. A press waits
    /// for the pointer to land, or the page could change before they saw what was pressed,
    /// then looks again, as the element may have moved meanwhile. It is refused when a dialog
    /// or a bar would take it.
    private static func center(_ selector: [String: Any]?, _ web: WKWebView, _ verb: String,
                               presses: Bool = true, at: CGPoint? = nil) async throws -> Spot {
        await mounted(web)
        func locate() async throws -> [String: Any]? {
            try await js(web, "return V.center(sel, press, at)",
                         ["sel": selector ?? NSNull(), "press": presses, "at": at.map { ["x": $0.x, "y": $0.y] } ?? NSNull()]) as? [String: Any]
        }
        var found = try await locate()
        if presses, let first = found, web.window?.isVisible == true, !Motion.reduced {
            show(first, web, verb)
            try await Task.sleep(for: .seconds(AgentControlActivity.glide))
            found = try await locate()
            // Another page may have come in meanwhile, with an element that matches too.
            try sameDocument(first["doc"] as? String, found?["doc"] as? String ?? "")
        }
        guard let found, let line = found["line"] as? [Double], line.count == 4, let doc = found["doc"] as? String else {
            throw ControlError("page_error", "no position for that element")
        }
        show(found, web, verb, pressed: presses)
        return (spot(line, web), doc, found["frame"] as? Bool == true, found["over"] as? String, found["menu"] as? Bool == true)
    }

    /// The middle of a box on the web view, in its window.
    private static func spot(_ box: [Double], _ web: WKWebView) -> NSPoint {
        let zoom = web.pageZoom, x = (box[0] + box[2] / 2) * zoom, y = (box[1] + box[3] / 2) * zoom
        return web.convert(NSPoint(x: x, y: web.isFlipped ? y : web.bounds.height - y), to: nil)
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
    /// command could otherwise read the page from before them. Waits for the page to see a
    /// `type` event, or for the document to go, as a click on a link makes it: a second
    /// from the last it saw, or five without an answer from a page that is busy.
    ///
    /// `located` is the document the target was found in. Nothing is sent until the page says
    /// that document is still showing, or, without one, that it answers at all; a slow page
    /// gets a second, longer try. Returns the document the event went to, and whether the page
    /// saw it. `unseen`: it goes to a frame, so the page won't.
    @discardableResult
    private static func delivered(_ type: String, _ web: WKWebView, in located: String? = nil, times: Int = 1, unseen: Bool = false,
                                  _ send: () async throws -> Void) async throws -> (doc: String, seen: Bool) {
        func seen(_ timeout: Double) async throws -> (String, Int) {
            guard let r = try await js(web, "return [V.doc, V.count(type)]", ["type": type], timeout: timeout) as? [Any],
                  r.count == 2, let doc = r[0] as? String, let n = r[1] as? Int else { throw busy }
            return (doc, n)
        }
        let before: (String, Int)
        if let quick = try? await seen(0.5) { before = quick } else { before = try await seen(3) }
        try Task.checkCancellation()
        try sameDocument(located, before.0)
        try await send()
        if unseen {
            try await Task.sleep(for: .milliseconds(200))
            note(web, "that went inside the frame, where what it changed can't be read; `vane browse screenshot` shows it")
            return (before.0, true)
        }
        var last = before.1, moved = Date.now, looks = 0, unanswered = 0
        // Looks are counted too: a second in which Vane itself was held up says nothing of the page.
        while unanswered < 10, looks < 10 || Date.now.timeIntervalSince(moved) < 1 {
            do {
                let now = try await seen(0.5)
                if now.0 != before.0 || now.1 >= before.1 + times { return (before.0, true) }
                if now.1 > last { last = now.1; moved = .now; looks = 0 }   // the rest of a long word is on its way
                looks += 1
                unanswered = 0
            } catch let error as ControlError where error.code == busy.code && PagePrinting.waiting.isEmpty {
                unanswered += 1   // at work on one event, and it gets the next only after that
            } catch { return (before.0, true) }   // gone, or held by a dialog or print panel (a pop-up's too) until someone answers
            try await Task.sleep(for: .milliseconds(25))
        }
        return (before.0, false)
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
            let id = (web as? LinkContextWebView)?.navigationOwner.map(ControlMethods.label(tab:)) ?? "TAB"
            throw ControlError.refused("that tab isn't showing; `vane activate \(id)` first")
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

    /// As a drag with no button down: WebKit turns plain movement away while the page isn't the
    /// active one, or the real pointer is elsewhere, and takes this as the same movement.
    private static func hover(_ web: WKWebView, at point: NSPoint) throws { try mouse(.leftMouseDragged, web, at: point, count: 0) }

    private static func mouse(_ type: NSEvent.EventType, _ web: WKWebView, at point: NSPoint, count: Int) throws {
        let window = try window(of: web)
        eventNumber += 1
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: eventNumber,
                                             clickCount: count, pressure: type == .leftMouseDown || type == .rightMouseDown ? 1 : 0) else {
            throw ControlError("failed", "could not make the mouse event")
        }
        // It counts as the user's, as any click does: a page's next download asks otherwise.
        AutoDownloads.note(event)
        switch type {
        case .leftMouseDown: web.mouseDown(with: event)
        case .leftMouseUp: web.mouseUp(with: event)
        case .rightMouseDown: web.rightMouseDown(with: event)
        case .rightMouseUp: web.rightMouseUp(with: event)
        default: web.mouseDragged(with: event)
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
        /// What people call keys, for the names pages know them by.
        private static let names = ["return": "Enter", "esc": "Escape", "del": "Delete", "up": "ArrowUp", "down": "ArrowDown",
                                    "left": "ArrowLeft", "right": "ArrowRight", "pgup": "PageUp", "pgdn": "PageDown"]
        private static let shifted = Dictionary(uniqueKeysWithValues: zip("`1234567890-=[]\\;',./", "~!@#$%^&*()_+{}|:\"<>?"))

        init(_ spec: String) throws {
            // `Control++` is the plus key too.
            let plus = spec == "+" || spec.hasSuffix("++")
            var parts = (plus ? String(spec.dropLast()) : spec).split(separator: "+").map(String.init)
            guard var key = plus ? "+" : parts.popLast() else { throw ControlError.bad("press takes a key, e.g. Enter or Control+a") }
            if key.count > 1 { key = Self.names[key.lowercased()] ?? ExtensionDebuggerAPI.keyCodes.keys.first { $0.lowercased() == key.lowercased() } ?? key }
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
            guard let keyCode = ExtensionDebuggerAPI.keyCodes[code] else {
                throw ControlError.bad("unknown key \(key); keys are a character, or Enter, Tab, Escape, Backspace, Delete, Space, ArrowDown, PageDown, Home, End, F1")
            }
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
        // Tab goes to buttons and links too, as in other browsers and whatever macOS is set to.
        let preferences = web.configuration.preferences, was = preferences.tabFocusesLinks, tabs = key.keyCode == ExtensionDebuggerAPI.keyCodes["Tab"]
        if tabs { preferences.tabFocusesLinks = true }
        defer { if tabs { preferences.tabFocusesLinks = was } }
        let framed = (try? await js(web, "return V.active()?.localName === 'iframe'", timeout: 0.5)) as? Bool == true
        let (doc, seen) = try await delivered("keyup", web, in: watched, unseen: framed) { try send(key, web) }
        if !seen { note(web, "Vane didn't see the key press arrive") }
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
            if type == .keyDown { AutoDownloads.note(event); ExtensionDebuggerAPI.markSynthesized(event); web.keyDown(with: event) }
            else { web.keyUp(with: event) }
        }
    }
}

private extension String {
    /// The rest, when it starts with `prefix`.
    func without(_ prefix: String) -> String? { hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil }
}
