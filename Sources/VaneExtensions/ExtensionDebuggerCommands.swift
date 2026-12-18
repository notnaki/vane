import AppKit
import JavaScriptCore
import WebKit
import vane

/// The `chrome.debugger` commands: Chrome DevTools Protocol methods answered with public
/// WebKit calls. The sessions, the bridge and the pill stay in `vane` (ExtensionDebugger.swift).
extension ExtensionDebuggerAPI {
    // MARK: Runtime.evaluate

    // Chrome evaluates with REPL semantics: top-level `await`, and the value of the last
    // expression. WebKit offers an async function body, where `await` works and only
    // `return` yields a value, so the last expression statement is rewritten to return.
    // No `eval`: a page's Content Security Policy would refuse it.
    // ponytail: a tokenizer, not a parser. It finds statement ends by `;`, by a block's
    // closing brace and by line breaks that end a statement; what it misreads fails to
    // compile and runs unchanged (no value). `var` and function declarations stay local
    // to the call. A real parser is the upgrade if either matters.
    private nonisolated static let rewriter = #"""
        (source, box) => {
          const n = source.length;
          const beforeRegex = /^(?:return|typeof|instanceof|in|of|new|delete|void|throw|case|do|else|yield|await)$/;
          const word = /[\w$\u0080-￿]+/y;
          // One token at i: [end, kind, text]. s literal, n line break, c blank, w word, p punctuation.
          const read = (i, prev) => {
            const c = source[i];
            if (c === '\n') return [i + 1, 'n'];
            if (/\s/.test(c)) return [i + 1, 'c'];
            if (source.startsWith('//', i)) { const e = source.indexOf('\n', i); return [e < 0 ? n : e, 'c']; }
            if (source.startsWith('/*', i)) {
              const e = source.indexOf('*/', i + 2), to = e < 0 ? n : e + 2;
              return [to, source.slice(i, to).includes('\n') ? 'n' : 'c'];
            }
            if (c === '"' || c === "'") {
              let j = i + 1;
              for (; j < n && source[j] !== c && source[j] !== '\n'; j++) if (source[j] === '\\') j++;
              return [Math.min(j + 1, n), 's'];
            }
            if (c === '`') {
              let j = i + 1;
              for (; j < n && source[j] !== '`'; j++) {
                if (source[j] === '\\') j++;
                else if (source[j] === '$' && source[j + 1] === '{') j = balanced(j + 1) - 1;
              }
              return [Math.min(j + 1, n), 's'];
            }
            if (c === '/' && (!prev || (prev[1] === 'p' && !')]'.includes(prev[2])) || (prev[1] === 'w' && beforeRegex.test(prev[2])))) {
              let j = i + 1, set = false;
              for (; j < n && source[j] !== '\n' && (set || source[j] !== '/'); j++) {
                if (source[j] === '\\') j++; else if (source[j] === '[') set = true; else if (source[j] === ']') set = false;
              }
              for (j++; j < n && /[a-z]/i.test(source[j]); j++);
              return [Math.min(j, n), 's'];
            }
            word.lastIndex = i;
            const found = word.exec(source);
            return found ? [i + found[0].length, 'w', found[0]] : [i + 1, 'p', c];
          };
          // From an opening bracket at i to just past its closer.
          const balanced = i => {
            let depth = 0, prev = null;
            while (i < n) {
              const t = read(i, prev);
              if (t[1] === 'p') { if ('([{'.includes(t[2])) depth++; else if (')]}'.includes(t[2]) && --depth === 0) return t[0]; }
              if (t[1] !== 'c' && t[1] !== 'n') prev = t;
              i = t[0];
            }
            return n;
          };
          const joinsNext = /^(?:in|of|instanceof|typeof|new|delete|void|else|do|try|finally|await|yield|case|extends|const|let|var|async|function|class|return|throw)$/;
          const joinsPrevious = /^(?:in|of|instanceof|else|catch|finally)$/;
          const blockish = /^(?:if|for|while|switch|try|function|class|async|with|do)$/;
          // The statements of the list in [from, to), each with its first token.
          const split = (from, to) => {
            const list = [];
            let start = -1, end = -1, first = null, prev = null, broke = false, i = from;
            const flush = () => { if (start >= 0) list.push({from: start, to: end, first}); start = -1; first = prev = null; };
            while (i < to) {
              let t = read(i, prev);
              if (t[1] === 'c') { i = t[0]; continue; }
              if (t[1] === 'n') { broke = true; i = t[0]; continue; }
              if (start >= 0) {
                const open = prev[1] === 'p' ? !')]}'.includes(prev[2]) : prev[1] === 'w' && joinsNext.test(prev[2]);
                const joins = t[1] === 'p' ? '.,=+-*/%<>&|^?:)]}(['.includes(t[2]) || (t[2] === '{' && prev[2] === ')')
                  : t[1] === 'w' && joinsPrevious.test(t[2]);
                const closed = prev[2] === '}' && (first.text === '{' || (first.kind === 'w' && blockish.test(first.text)))
                  && !(t[1] === 'w' && /^(?:else|catch|finally|while)$/.test(t[2]));
                if ((broke && !open && !joins) || (closed && !(t[1] === 'p' && '.,=)]('.includes(t[2])))) flush();
              }
              broke = false;
              if (t[1] === 'p' && t[2] === ';') { flush(); i = t[0]; continue; }
              const at = i, opener = t[1] === 'p' && '([{'.includes(t[2]) ? t[2] : null;
              if (opener) t = [Math.min(balanced(i), to), 'p', {'(': ')', '[': ']', '{': '}'}[opener]];
              if (start < 0) { start = at; first = {kind: t[1], text: opener ?? t[2], to: t[0]}; }
              end = t[0]; prev = t; i = t[0];
            }
            flush();
            return list;
          };
          const fixed = /^(?:var|let|const|function|class|if|for|while|do|switch|try|return|throw|import|export|with)$/;
          const rewrite = (from, to, depth = 0) => {
            if (depth > 32) return null;
            const list = split(from, to);
            for (let k = list.length - 1; k >= 0; k--) {
              const {from, to, first} = list[k];
              if (first.kind === 'w' && /^(?:break|continue|debugger)$/.test(first.text)) continue;
              if (first.kind === 'p' && first.text === '{') return first.to === to ? rewrite(from + 1, to - 1, depth + 1) : null;
              if (first.kind === 'w') {
                if (fixed.test(first.text) || /^async\s+function\b/.test(source.slice(from, from + 64))) return null;
                const label = /^[\w$]+\s*:\s*/.exec(source.slice(from, to));
                if (label) return rewrite(from + label[0].length, to, depth + 1);
              }
              return source.slice(0, from) + 'return new ' + box + '((\n' + source.slice(from, to) + '\n))' + source.slice(to);
            }
            return null;
          };
          return rewrite(0, n);
        }
        """#

    // A context of Vane's own, never a page's: nothing from it runs in a page, and its
    // answers are text. JavaScriptCore locks it, so any thread may call in.
    private nonisolated(unsafe) static let tools: JSValue? = JSContext().evaluateScript("""
        ({rewrite: \(rewriter),
          // The Function constructor takes a body only if it is one function's body, whole:
          // text that closes the function early and carries on is a SyntaxError here.
          compiles: source => { try { new (async function () {}).constructor(source); return null; } catch (error) { return String(error); } }})
        """)

    /// Above this the tokenizer is skipped and the code runs unchanged, for no value.
    nonisolated static let rewriteLimit = 512 * 1024

    /// `source` with its last expression statement returned through `new <box>(…)`, or
    /// `nil` when it ends in something else (a declaration, a loop, an explicit `return`).
    nonisolated static func returningLast(_ source: String, box: String) -> String? {
        guard source.utf16.count <= rewriteLimit,
              let result = tools?.invokeMethod("rewrite", withArguments: [source, box]), result.isString else { return nil }
        return result.toString()
    }

    /// Why `body` is not the whole body of one async function, or `nil` when it is. Only
    /// such a body may be placed in `evaluation`: it cannot end the function it is put in.
    nonisolated static func syntaxError(in body: String) -> String? {
        guard let result = tools?.invokeMethod("compiles", withArguments: [body]) else { return "SyntaxError" }
        return result.isNull ? nil : result.toString()
    }

    /// The body to run for `source`: its REPL form when that compiles, else as written.
    /// Decided here, off the main thread, so a page never compiles a body Vane has not.
    nonisolated static func body(for source: String, box: String) async -> Body {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                if let last = returningLast(source, box: box), syntaxError(in: last) == nil { continuation.resume(returning: .run(last)) }
                else if let error = syntaxError(in: source) { continuation.resume(returning: .syntax(error)) }
                else { continuation.resume(returning: .run(source)) }
            }
        }
    }

    enum Body: Equatable, Sendable { case run(String), syntax(String) }

    /// The function body WebKit runs for one evaluation; `body` has passed `syntaxError`.
    /// The origin is checked before anything of the caller's runs (the page probe already
    /// checked host access for the full address; a path inside one origin is no boundary,
    /// and single-page apps change theirs constantly). Only names carrying
    /// `token` are in scope of the caller's code, so none can shadow a page global it
    /// meant to read; `location` is the window's own, which a page cannot replace.
    nonisolated static func evaluation(_ body: String, token: String) -> String {
        """
        if (location.origin !== \(token)_options.origin) return JSON.stringify({moved: true});
        class \(token) { constructor(value) { this.value = value; } }
        const \(token)_run = (async function () {
        \(body)
        }).call(globalThis).then(value => [false, value], error => [true, error]);
        return (async (run, box, options) => {
          const describe = (v, byValue) => {
            const t = typeof v;
            if (v === undefined) return {type: 'undefined'};
            if (v === null) return {type: 'object', subtype: 'null', value: null};
            if (t === 'boolean' || t === 'string') return {type: t, value: v};
            if (t === 'number') {
              const text = Object.is(v, -0) ? '-0' : String(v);
              return Number.isFinite(v) && text !== '-0' ? {type: t, value: v, description: text} : {type: t, unserializableValue: text, description: text};
            }
            if (t === 'bigint') return {type: t, unserializableValue: v + 'n', description: v + 'n'};
            if (t === 'symbol') return {type: t, description: String(v)};
            if (t === 'function') return {type: t, className: 'Function', description: Function.prototype.toString.call(v)};
            let className = 'Object';
            try { className = v.constructor?.name || Object.prototype.toString.call(v).slice(8, -1); } catch {}
            const subtype = Array.isArray(v) ? 'array' : v instanceof Error ? 'error' : v instanceof Node ? 'node'
              : v instanceof Date ? 'date' : v instanceof RegExp ? 'regexp' : v instanceof Promise ? 'promise'
              : v instanceof Map ? 'map' : v instanceof Set ? 'set' : undefined;
            const result = {type: 'object', className, description: className};
            if (subtype) result.subtype = subtype;
            if (subtype === 'error') result.description = String(v) + (v.stack ? '\\n' + String(v.stack).split('\\n').map(line => '    at ' + line).join('\\n') : '');
            else if (subtype === 'array') result.description = 'Array(' + v.length + ')';
            else if (subtype === 'node') result.description = v.nodeName.toLowerCase() + (v.id ? '#' + v.id : '');
            else if (subtype === 'date' || subtype === 'regexp') result.description = String(v);
            if (byValue) result.value = JSON.parse(JSON.stringify(v) ?? 'null');
            return result;
          };
          const work = (async () => {
            let [thrown, value] = await run;
            if (!thrown && value instanceof box) {
              value = value.value;
              if (options.awaitPromise) try { value = await value; } catch (error) { thrown = true; value = error; }
            }
            return [thrown, value];
          })();
          const [thrown, value] = await (options.timeout > 0 ? Promise.race([work, new Promise(resolve =>
            setTimeout(resolve, options.timeout, [true, new Error('Script execution was terminated')]))]) : work);
          try {
            if (!thrown) return JSON.stringify({result: describe(value, options.returnByValue)});
            const exception = describe(value, false);
            return JSON.stringify({result: exception, exceptionDetails: {exceptionId: 1, text: 'Uncaught', lineNumber: 0, columnNumber: 0, exception}});
          } catch (error) { return JSON.stringify({failed: 'Object reference chain is too long'}); }
        })(\(token)_run, \(token), \(token)_options);
        """
    }

    // MARK: Input

    /// DOM `code` to the Mac virtual key code WebKit derives it back from.
    nonisolated static let keyCodes: [String: UInt16] = [
        "KeyA": 0, "KeyS": 1, "KeyD": 2, "KeyF": 3, "KeyH": 4, "KeyG": 5, "KeyZ": 6, "KeyX": 7, "KeyC": 8, "KeyV": 9,
        "KeyB": 11, "KeyQ": 12, "KeyW": 13, "KeyE": 14, "KeyR": 15, "KeyY": 16, "KeyT": 17, "Digit1": 18, "Digit2": 19,
        "Digit3": 20, "Digit4": 21, "Digit6": 22, "Digit5": 23, "Equal": 24, "Digit9": 25, "Digit7": 26, "Minus": 27,
        "Digit8": 28, "Digit0": 29, "BracketRight": 30, "KeyO": 31, "KeyU": 32, "BracketLeft": 33, "KeyI": 34, "KeyP": 35,
        "Enter": 36, "KeyL": 37, "KeyJ": 38, "Quote": 39, "KeyK": 40, "Semicolon": 41, "Backslash": 42, "Comma": 43,
        "Slash": 44, "KeyN": 45, "KeyM": 46, "Period": 47, "Tab": 48, "Space": 49, "Backquote": 50, "Backspace": 51,
        "Escape": 53, "NumpadEnter": 76, "F5": 96, "F6": 97, "F7": 98, "F3": 99, "F8": 100, "F9": 101, "F11": 103,
        "F10": 109, "F12": 111, "Home": 115, "PageUp": 116, "Delete": 117, "F4": 118, "End": 119, "F2": 120,
        "PageDown": 121, "F1": 122, "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126
    ]

    /// What AppKit puts in `characters` for keys that type nothing.
    nonisolated static let functionCharacters: [String: Int] = [
        "Enter": 0x0D, "NumpadEnter": 0x03, "Tab": 0x09, "Backspace": 0x7F, "Escape": 0x1B, "Delete": NSDeleteFunctionKey,
        "ArrowUp": NSUpArrowFunctionKey, "ArrowDown": NSDownArrowFunctionKey, "ArrowLeft": NSLeftArrowFunctionKey,
        "ArrowRight": NSRightArrowFunctionKey, "Home": NSHomeFunctionKey, "End": NSEndFunctionKey,
        "PageUp": NSPageUpFunctionKey, "PageDown": NSPageDownFunctionKey, "F1": NSF1FunctionKey, "F2": NSF2FunctionKey,
        "F3": NSF3FunctionKey, "F4": NSF4FunctionKey, "F5": NSF5FunctionKey, "F6": NSF6FunctionKey, "F7": NSF7FunctionKey,
        "F8": NSF8FunctionKey, "F9": NSF9FunctionKey, "F10": NSF10FunctionKey, "F11": NSF11FunctionKey, "F12": NSF12FunctionKey
    ]

    /// Editing commands a ⌘ shortcut may name. A selector from an extension is never
    /// performed unless it is one of these, by name: no prefix admits `scrollWheel`.
    nonisolated static let editingCommands: Set<String> = Set([
        "selectAll", "copy", "cut", "paste", "pasteAsPlainText", "undo", "redo",
        "deleteBackward", "deleteForward", "deleteWordBackward", "deleteWordForward",
        "deleteToBeginningOfLine", "deleteToEndOfLine"
    ] + ["Left", "Right", "Up", "Down", "WordLeft", "WordRight", "ToBeginningOfLine", "ToEndOfLine", "ToLeftEndOfLine",
         "ToRightEndOfLine", "ToBeginningOfDocument", "ToEndOfDocument"].flatMap { ["move" + $0, "move" + $0 + "AndModifySelection"] })
    /// Chrome matches these regardless of case (Puppeteer sends `SelectAll`).
    nonisolated static func editingCommand(_ name: String) -> String? {
        editingCommands.first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// CDP's modifier bits: Alt 1, Ctrl 2, Meta 4, Shift 8.
    nonisolated static func flags(_ modifiers: Int) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers & 1 != 0 { flags.insert(.option) }
        if modifiers & 2 != 0 { flags.insert(.control) }
        if modifiers & 4 != 0 { flags.insert(.command) }
        if modifiers & 8 != 0 { flags.insert(.shift) }
        return flags
    }
}

extension ExtensionDebugger {
    // MARK: Requests

    /// Every bridge call but `contexts`, which `handle` answers (ExtensionDebuggerBridge).
    func answer(_ request: ExtensionDebuggerAPI.Request, tab shim: ExtTab?,
                for context: WKWebExtensionContext) async throws -> ExtensionBridgeReply {
        let key = ObjectIdentifier(context)
        guard ExtensionDebuggerAPI.declared(context.webExtension.manifest) else {
            throw ExtensionHost.Failure("This extension has not requested the debugger permission.")
        }
        let label = request.values["tabId"].flatMap(Int.init) ?? -1
        func attached() -> Session? {
            guard let tab = shim?.tab else { return nil }
            return sessions.first { $0.context === context && $0.tab === tab }
        }
        switch request.operation {
        case "targets":
            return reply(sessions.filter { $0.context === context }.map(\.label), for: context)
        case "events":
            let next = logs[key]?.next ?? 0
            guard let after = request.values["after"].flatMap(Int.init) else {
                return reply(["cursor": next, "events": [Any](), "idle": !sessions.contains { $0.context === context }], for: context)
            }
            if after >= next, sessions.contains(where: { $0.context === context }) {
                // Eight calls are held open per extension. One more is answered empty, but
                // not at once: its caller asks again as soon as it hears.
                if (waiters[key]?.count ?? 0) < 8 { await wait(key) } else { try? await Task.sleep(for: .seconds(crowdedPollDelay)) }
            }
            let log = logs[key]
            return reply(["cursor": log?.next ?? 0, "events": (log?.items ?? []).filter { $0.sequence >= after }.map(\.item),
                          "idle": !sessions.contains { $0.context === context }], for: context)
        case "attach":
            let page = try await page(shim, label: label, for: context)
            guard session(on: page.tab.id) == nil else {
                throw ExtensionHost.Failure("Another debugger is already attached to the tab with id: \(label).")
            }
            let session = Session(context: context, tab: page.tab, label: label)
            sessions.append(session)
            used[page.tab.id] = (context.baseURL.host ?? "", .now)
            return reply(["cursor": logs[key]?.next ?? 0], for: context)
        case "detach":
            guard let session = attached() else {
                throw ExtensionHost.Failure("Debugger is not attached to the tab with id: \(label).")
            }
            sessions.removeAll { $0 === session }
            release(session)
            return reply([String: Any](), for: context)
        case "sendCommand":
            guard let session = attached() else {
                throw ExtensionHost.Failure("Debugger is not attached to the tab with id: \(label).")
            }
            let page = try await page(shim, label: label, for: context)
            // Stop, or a detach, while the page was being asked: nothing runs after it.
            guard sessions.contains(where: { $0 === session }) else {
                throw ExtensionHost.Failure("Debugger is not attached to the tab with id: \(label).")
            }
            used[page.tab.id] = (context.baseURL.host ?? "", .now)
            let parameters = (try? JSONSerialization.jsonObject(with: Data((request.values["params"] ?? "{}").utf8))) as? [String: Any] ?? [:]
            let result = try await command(request.values["method"] ?? "", parameters, session: session, page: page,
                                           shim: shim, context: context)
            guard sessions.contains(where: { $0 === session }) else { throw ExtensionHost.Failure("Detached while handling command.") }
            return reply(result, for: context)
        default:
            throw ExtensionHost.Failure("Unknown bridge request.")
        }
    }

    // MARK: The page

    private struct Page {
        let tab: Tab
        let web: WKWebView
        package let url: URL
        /// The address as the page gave it, for comparing with what the page gives later.
        let href: String
        let scroll: CGPoint
        /// When the loaded document began: its identity, which a reload changes too.
        let began: Double
    }

    private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

    /// One WebKit call with a completion handler, bounded: a hung page fails the command.
    private func bounded<Value>(_ work: (@escaping (Result<Value, any Error>) -> Void) -> Void) async throws -> Value {
        // Main actor on both sides: the value never leaves it.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Unchecked<Value>, any Error>) in
            var done = false
            let finish: (Result<Value, any Error>) -> Void = { result in
                guard !done else { return }
                done = true
                continuation.resume(with: result.map(Unchecked.init))
            }
            work(finish)
            DispatchQueue.main.asyncAfter(deadline: .now() + patience) {
                finish(.failure(ExtensionDebuggerAPI.failure(-32000, "The page did not answer in time.")))
            }
        }.value
    }

    /// The tab's page, if this extension may drive it now: an open tab it can see, on
    /// screen under its pill, showing a website it has host access to. Checked against the
    /// document that is actually loaded, which is not always the address the tab reports
    /// while it navigates.
    // ponytail: checked once per command, before it runs. `Runtime.evaluate` checks the
    // address again inside the page and a screenshot is checked again once taken; input
    // checks again only that the page is still showing, so a navigation in the few
    // milliseconds between check and delivery lands on the new page.
    private func probe(_ web: WKWebView) async throws -> [Any] {
        try await bounded { finish in
            web.evaluateJavaScript("[location.href, scrollX, scrollY, performance.timeOrigin]", in: nil, in: .defaultClient) { result in
                finish(result.flatMap { value in
                    (value as? [Any]).map(Result.success) ?? .failure(ExtensionDebuggerAPI.failure(-32000, "Inspected target navigated or closed"))
                })
            }
        }
    }

    private func allows(_ url: URL, _ shim: ExtTab, _ context: WKWebExtensionContext) -> Bool {
        switch context.permissionStatus(for: url, in: shim) {
        case .grantedExplicitly, .grantedImplicitly: true
        default: false
        }
    }

    private func page(_ shim: ExtTab?, label: Int, for context: WKWebExtensionContext) async throws -> Page {
        guard let shim, let tab = shim.tab, let web = shim.webView(for: context),
              !tab.isPrivate || context.hasAccessToPrivateData else {
            throw ExtensionHost.Failure("No tab with given id \(label).")
        }
        let showing = ExtensionDebuggerAPI.isShowing(web)
        // Refused, or taken back since the last command: off the stage, too. Nothing is
        // asked yet: only for a page it could drive (below), and never for one in plain
        // sight without its pill, as a Peek is, which is no background tab.
        if !showing, Self.inPlainSight(web) || (!ExtensionDebuggerAPI.reachesBackground(context) && Self.answered(context)) {
            ExtensionDebuggerAPI.unstage(web)
            throw ExtensionHost.Failure(Self.offScreen)
        }
        let probe = try await probe(web)
        guard probe.count == 4, let href = probe[0] as? String, let url = URL(string: href),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw ExtensionHost.Failure("Cannot attach to this target.")
        }
        guard allows(url, shim, context) else {
            throw ExtensionHost.Failure("Cannot access contents of the page. Extension manifest must request permission to access the respective host.")
        }
        // Asked again: the user may have switched tabs during the probe.
        if !ExtensionDebuggerAPI.isShowing(web) {
            guard !Self.inPlainSight(web) else { throw ExtensionHost.Failure(Self.offScreen) }
            try mayReachBackground(context)
        }
        return Page(tab: tab, web: web, url: url, href: href,
                    scroll: CGPoint(x: (probe[1] as? Double) ?? 0, y: (probe[2] as? Double) ?? 0),
                    began: (probe[3] as? Double) ?? 0)
    }

    // MARK: Commands

    private func command(_ method: String, _ parameters: [String: Any], session: Session, page: Page,
                         shim: ExtTab?, context: WKWebExtensionContext) async throws -> Any {
        let none = [String: Any]()
        switch method {
        case "Runtime.evaluate": return try await evaluate(parameters, page, session)
        case "Page.captureScreenshot": return try await screenshot(parameters, page, context)
        case "Input.dispatchMouseEvent": try mouse(parameters, page.web, context); return none
        case "Input.dispatchKeyEvent": try key(parameters, page.web, context); return none
        case "Input.insertText":
            guard let text = parameters["text"] as? String else { throw ExtensionDebuggerAPI.failure(-32602, "Invalid parameters: text") }
            try insert(text, page.web, context)
            return none
        case "Page.navigate":
            guard let url = (parameters["url"] as? String).flatMap(URL.init(string:)),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                throw ExtensionDebuggerAPI.failure(-32000, "Cannot navigate to invalid URL")
            }
            // Stricter than Chrome: the debugger takes a tab no further than its extension may read.
            guard let shim, allows(url, shim, context) else {
                throw ExtensionDebuggerAPI.failure(-32000, "Cannot navigate to a page this extension has no access to")
            }
            page.tab.navigate(to: url)
            return ["frameId": frameID(session), "loaderId": loaderID(page)]
        case "Page.reload":
            page.tab.reload()
            return none
        case "Page.getFrameTree":
            return ["frameTree": ["frame": [
                "id": frameID(session), "loaderId": loaderID(page), "url": page.url.absoluteString,
                "domainAndRegistry": page.url.host ?? "", "securityOrigin": ExtensionDebuggerAPI.origin(of: page.url), "mimeType": "text/html",
                "secureContextType": page.url.scheme == "https" ? "Secure" : "InsecureScheme",
                "crossOriginIsolatedContextType": "NotIsolated", "gatedAPIFeatures": [String]()
            ] as [String: Any]]]
        case "Page.bringToFront":
            try await shim?.activate(for: context)
            return none
        // Accepted so an attach sequence completes. Nothing is switched on: these domains'
        // events (console, network, dialogs, screencast frames) are never sent.
        case "Page.enable", "Page.disable", "Runtime.enable", "Runtime.disable", "Network.enable", "Network.disable",
             "Network.setBypassServiceWorker", "Emulation.setFocusEmulationEnabled", "Page.startScreencast",
             "Page.stopScreencast", "Input.cancelDragging":
            return none
        case "Page.handleJavaScriptDialog":
            throw ExtensionDebuggerAPI.failure(-32602, "No dialog is showing")
        default:
            throw ExtensionDebuggerAPI.failure(-32601, "'\(method)' wasn't found")
        }
    }

    private func frameID(_ session: Session) -> String { "vane-frame-" + session.tabID.uuidString }
    private func loaderID(_ page: Page) -> String { "vane-loader-\(page.began)" }

    private func evaluate(_ parameters: [String: Any], _ page: Page, _ session: Session) async throws -> Any {
        guard let expression = parameters["expression"] as? String else {
            throw ExtensionDebuggerAPI.failure(-32602, "Invalid parameters: expression")
        }
        let token = "__vane" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let options: [String: Any] = [
            "origin": ExtensionDebuggerAPI.origin(of: page.url),
            "awaitPromise": parameters["awaitPromise"] as? Bool ?? false,
            "returnByValue": parameters["returnByValue"] as? Bool ?? false,
            "timeout": parameters["timeout"] as? Double ?? 0
        ]
        let exception: (String) -> [String: Any] = { description in
            let exception: [String: Any] = ["type": "object", "subtype": "error", "className": "SyntaxError", "description": description]
            return ["result": exception, "exceptionDetails": ["exceptionId": 1, "text": "Uncaught", "lineNumber": 0, "columnNumber": 0,
                                                               "scriptId": "0", "exception": exception] as [String: Any]]
        }
        let body: String
        switch await ExtensionDebuggerAPI.body(for: expression, box: token) {
        case .run(let compiled): body = compiled
        case .syntax(let error): return exception(error)
        }
        // The compile awaited: the user may have switched tabs, or pressed Stop, since the page was checked.
        guard sessions.contains(where: { $0 === session }) else { throw ExtensionHost.Failure("Detached while handling command.") }
        guard ExtensionDebuggerAPI.isShowing(page.web)
                || (ExtensionDebuggerAPI.reachesBackground(session.context) && !Self.inPlainSight(page.web)) else {
            throw ExtensionHost.Failure(Self.offScreen)
        }
        let outcome: Result<Any, any Error> = try await bounded { finish in
            page.web.callAsyncJavaScript(ExtensionDebuggerAPI.evaluation(body, token: token),
                                         arguments: [token + "_options": options], in: nil, in: .page) { finish(.success($0)) }
        }
        switch outcome {
        case .success(let value):
            guard let text = value as? String,
                  let answer = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
                throw ExtensionDebuggerAPI.failure(-32000, "The page returned no result.")
            }
            if answer["moved"] != nil { throw ExtensionDebuggerAPI.failure(-32000, "Inspected target navigated or closed") }
            if let failed = answer["failed"] as? String { throw ExtensionDebuggerAPI.failure(-32000, failed) }
            return answer
        case .failure(let error):
            let error = error as NSError
            let message = error.userInfo["WKJavaScriptExceptionMessage"] as? String ?? ""
            guard error.domain == WKErrorDomain, error.code == WKError.javaScriptExceptionOccurred.rawValue,
                  message.hasPrefix("SyntaxError") else {
                throw ExtensionDebuggerAPI.failure(-32000, "Inspected target navigated or closed")
            }
            return exception(message)
        }
    }

    private func screenshot(_ parameters: [String: Any], _ page: Page, _ context: WKWebExtensionContext) async throws -> Any {
        let format = parameters["format"] as? String ?? "png"
        guard format == "png" || format == "jpeg" else {
            throw ExtensionDebuggerAPI.failure(-32602, "Invalid parameters: Vane captures png and jpeg only")
        }
        let configuration = WKSnapshotConfiguration()
        if let clip = parameters["clip"] as? [String: Any] {
            guard let x = clip["x"] as? Double, let y = clip["y"] as? Double, let width = clip["width"] as? Double,
                  let height = clip["height"] as? Double, width > 0, height > 0 else {
                throw ExtensionDebuggerAPI.failure(-32602, "Invalid parameters: clip")
            }
            // The clip is in document pixels; a snapshot is cut from the view.
            let zoom = page.web.pageZoom
            configuration.rect = CGRect(x: (x - page.scroll.x) * zoom, y: (y - page.scroll.y) * zoom,
                                        width: width * zoom, height: height * zoom)
            // Bounded, so a huge scale cannot ask for an image the size of memory.
            let scale = min(max(clip["scale"] as? Double ?? 1, 0.01), 4)
            configuration.snapshotWidth = NSNumber(value: min(width * scale, 16_384))
        }
        let showing = ExtensionDebuggerAPI.isShowing(page.web)
        if !showing {
            _ = try window(of: page.web, context)
            // A page off screen presents no updates to wait for; WebKit paints it afresh.
            configuration.afterScreenUpdates = false
        }
        let image: NSImage = try await bounded { finish in
            page.web.takeSnapshot(with: configuration) { image, error in
                finish(image.map(Result.success) ?? .failure(error ?? ExtensionDebuggerAPI.failure(-32000, "Unable to capture screenshot")))
            }
        }
        // The picture is of whatever was on screen when it was taken: only this document's.
        let after = try await probe(page.web)
        guard after.count == 4, let moved = (after[0] as? String).flatMap(URL.init(string:)),
              ExtensionDebuggerAPI.origin(of: moved) == ExtensionDebuggerAPI.origin(of: page.url),
              after[3] as? Double == page.began,
              ExtensionDebuggerAPI.isShowing(page.web)
                || (!showing && ExtensionDebuggerAPI.reachesBackground(context) && !Self.inPlainSight(page.web)) else {
            throw ExtensionDebuggerAPI.failure(-32000, "Inspected target navigated or closed")
        }
        guard let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil).map(NSBitmapImageRep.init(cgImage:)),
              let data = format == "png" ? bitmap.representation(using: .png, properties: [:])
                : bitmap.representation(using: .jpeg, properties: [.compressionFactor: min(max((parameters["quality"] as? Double ?? 80) / 100, 0), 1)]) else {
            throw ExtensionDebuggerAPI.failure(-32000, "Unable to capture screenshot")
        }
        return ["data": data.base64EncodedString()]
    }

    // Input reaches the page as AppKit events handed straight to its web view: WebKit
    // treats them as the user's, so the page sees trusted events. Nothing is posted to
    // the system and the pointer never moves. A page the user is not looking at is driven
    // only if they let the extension reach background tabs (`reachesBackground`): it
    // stays where it is, hidden in the window, or goes to the stage
    // (`ExtensionDebuggerAPI.stage`), and its sidebar row shows who is driving it. Many
    // such pages can be driven at once, as in Chrome.

    /// Controlling background tabs is a permission of its own, asked for the first time an
    /// extension reaches for a tab off screen that it could otherwise drive, and remembered
    /// either way. The Extensions page shows it and changes it.
    static var askBackground: @MainActor (_ name: String?) -> Bool = { name in
        // The user is often in another app while an agent works: the Dock says so; nothing is
        // brought forward over what they are doing.
        NSApp.requestUserAttention(.informationalRequest)
        return backgroundAlert(name).runModal() == .alertSecondButtonReturn
    }

    static func backgroundAlert(_ name: String?) -> StyledAlert {
        let alert = StyledAlert()
        alert.symbol = "cursorarrow.rays"
        alert.messageText = "Allow “\(name ?? "An extension")” to control tabs in the background?"
        alert.informativeText = "It could read, click, type in and take pictures of tabs you are not looking at, "
            + "several at once. Their rows in the sidebar show it. You can change this in Extensions."
        alert.addButton(withTitle: "Don't Allow")
        alert.addButton(withTitle: "Allow")
        return alert
    }
    /// Extensions (by host) whose question is on screen: one question at a time each.
    private static var asking = Set<String>()

    private static func key(_ context: WKWebExtensionContext) -> String {
        ExtensionDebuggerAPI.backgroundKey + "." + (context.baseURL.host ?? "")
    }

    /// On screen without its pill, as a Peek is: no background tab, and never driven.
    static func inPlainSight(_ web: WKWebView) -> Bool {
        !ExtensionDebuggerAPI.isShowing(web) && web.window?.isVisible == true && !web.isHiddenOrHasHiddenAncestor
    }

    /// Whether the user has answered for this extension, either way.
    static func answered(_ context: WKWebExtensionContext) -> Bool { UserDefaults.vane.object(forKey: key(context)) != nil }

    /// Throws unless this extension may drive a tab off screen. Never answered, it asks the
    /// user, without waiting: the command fails at once saying so, and the agent tries
    /// again once they have answered. Nothing is held open meanwhile.
    private func mayReachBackground(_ context: WKWebExtensionContext) throws {
        if ExtensionDebuggerAPI.reachesBackground(context) { return }
        guard !Self.answered(context) else { throw ExtensionHost.Failure(Self.offScreen) }
        let owner = context.baseURL.host ?? "", key = Self.key(context), name = context.webExtension.displayName
        if Self.asking.insert(owner).inserted {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let allowed = Self.askBackground(name)
                    if UserDefaults.vane.object(forKey: key) == nil { UserDefaults.vane.set(allowed, forKey: key) }
                    Self.asking.remove(owner)
                }
            }
        }
        throw ExtensionHost.Failure(Self.awaitingAnswer)
    }

    static let awaitingAnswer = "This tab is not on screen. Vane is asking the user whether this extension may control "
        + "background tabs. Wait for their answer before trying again."

    /// Written for the agent reading it: the reason, and that retrying will not help, so an
    /// extension like Claude stops rather than spending turns on a tab it cannot reach.
    static let offScreen = "This tab is not on screen, and Vane lets this extension control only the tab the user is "
        + "looking at: the user has not allowed it to control background tabs. Retrying will not help. Ask the user to "
        + "switch to this tab, or to turn on \"Control background tabs\" for this extension in Vane's Extensions settings."

    /// Asked again as the event is made: the user may have switched tabs since `page`, and
    /// the page they left stays in the window, hidden.
    private func window(of web: WKWebView, _ context: WKWebExtensionContext) throws -> NSWindow {
        if ExtensionDebuggerAPI.isShowing(web), let window = web.window { return window }
        // Taken back since the last command: off the stage, too.
        guard ExtensionDebuggerAPI.reachesBackground(context), !Self.inPlainSight(web) else {
            ExtensionDebuggerAPI.unstage(web)
            throw ExtensionDebuggerAPI.failure(-32000, Self.offScreen)
        }
        guard let window = ExtensionDebuggerAPI.stage(web) else { throw ExtensionDebuggerAPI.failure(-32000, Self.offScreen) }
        return window
    }

    private func insert(_ text: String, _ web: WKWebView, _ context: WKWebExtensionContext) throws {
        _ = try window(of: web, context)
        // The web view is its own text input client; AppKit's header does not say so.
        if let client = web as? NSTextInputClient { client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        else { web.insertText(text) }
    }

    private func mouse(_ parameters: [String: Any], _ web: WKWebView, _ context: WKWebExtensionContext) throws {
        guard let type = parameters["type"] as? String, let x = parameters["x"] as? Double, let y = parameters["y"] as? Double else {
            throw ExtensionDebuggerAPI.failure(-32602, "Invalid parameters: type, x and y are required")
        }
        let window = try window(of: web, context)
        let zoom = web.pageZoom
        let location = web.convert(NSPoint(x: x * zoom, y: web.isFlipped ? y * zoom : web.bounds.height - y * zoom), to: nil)
        let flags = ExtensionDebuggerAPI.flags(parameters["modifiers"] as? Int ?? 0)
        let button = parameters["button"] as? String ?? "none", held = parameters["buttons"] as? Int ?? 0
        if type == "mouseWheel" {
            // AppKit builds no scroll event by hand. One from Core Graphics has no window,
            // and reports its screen position where WebKit reads a window position.
            // Checked, not converted: Int32(_:) traps past its range, and that took the app down.
            func delta(_ key: String) throws -> Int32 {
                let d = parameters[key] as? Double ?? 0
                guard d.isFinite, let v = Int32(exactly: (-d).rounded()) else {
                    throw ExtensionDebuggerAPI.failure(-32602, "Invalid parameters: \(key)")
                }
                return v
            }
            guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                      wheel1: try delta("deltaY"), wheel2: try delta("deltaX"), wheel3: 0) else {
                throw ExtensionDebuggerAPI.failure(-32000, "Unable to create the scroll event")
            }
            wheel.location = CGPoint(x: location.x, y: (NSScreen.screens.first?.frame.height ?? 0) - location.y)
            wheel.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
            guard let event = NSEvent(cgEvent: wheel) else { throw ExtensionDebuggerAPI.failure(-32000, "Unable to create the scroll event") }
            web.scrollWheel(with: event)
            return
        }
        let right = button == "right" || (button == "none" && held & 2 != 0)
        guard button != "middle", button != "back", button != "forward" else {
            throw ExtensionDebuggerAPI.failure(-32602, "Invalid parameters: Vane sends the left and right buttons only")
        }
        let kind: NSEvent.EventType
        switch type {
        case "mousePressed": kind = right ? .rightMouseDown : .leftMouseDown
        case "mouseReleased": kind = right ? .rightMouseUp : .leftMouseUp
        case "mouseMoved": kind = held == 0 ? .mouseMoved : right ? .rightMouseDragged : .leftMouseDragged
        default: throw ExtensionDebuggerAPI.failure(-32602, "Invalid parameters: type")
        }
        eventNumber += 1
        guard let event = NSEvent.mouseEvent(with: kind, location: location, modifierFlags: flags,
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: eventNumber,
                                             clickCount: kind == .mouseMoved ? 0 : parameters["clickCount"] as? Int ?? 1,
                                             pressure: type == "mousePressed" || held != 0 ? 1 : 0) else {
            throw ExtensionDebuggerAPI.failure(-32000, "Unable to create the mouse event")
        }
        switch kind {
        case .leftMouseDown:
            // A click focuses the page only when nothing else holds the keyboard. The user
            // typing in the address bar, a side panel or another pane keeps it; the
            // extension's keys and text are handed to the page directly either way.
            // A page in the background never takes the keyboard from the user.
            if window.firstResponder === window, ExtensionDebuggerAPI.isShowing(web) { window.makeFirstResponder(web) }
            web.evaluateJavaScript(ExtensionDebuggerAPI.armDragGuard(true), in: nil, in: .defaultClient)
            web.mouseDown(with: event)
        case .leftMouseUp: web.mouseUp(with: event)
        case .rightMouseDown: web.rightMouseDown(with: event)
        case .rightMouseUp: web.rightMouseUp(with: event)
        case .leftMouseDragged: web.mouseDragged(with: event)
        case .rightMouseDragged: web.rightMouseDragged(with: event)
        default: web.mouseMoved(with: event)
        }
    }

    private func key(_ parameters: [String: Any], _ web: WKWebView, _ context: WKWebExtensionContext) throws {
        guard let type = parameters["type"] as? String else { throw ExtensionDebuggerAPI.failure(-32602, "Invalid parameters: type") }
        let window = try window(of: web, context)
        let text = parameters["text"] as? String ?? "", name = parameters["key"] as? String ?? ""
        let code = parameters["code"] as? String ?? ""
        if type == "char" {
            if !text.isEmpty { try insert(text, web, context) }
            return
        }
        guard type == "keyDown" || type == "rawKeyDown" || type == "keyUp" else {
            throw ExtensionDebuggerAPI.failure(-32602, "Invalid parameters: type")
        }
        // A modifier on its own changes flags and types nothing.
        guard !["Shift", "Control", "Alt", "Meta", "CapsLock"].contains(name) else { return }
        guard let keyCode = ExtensionDebuggerAPI.keyCodes[code] ?? ExtensionDebuggerAPI.keyCodes[name] else {
            // No such key on this keyboard: its text still arrives.
            if type != "keyUp", !text.isEmpty { try insert(text, web, context) }
            return
        }
        let modifiers = parameters["modifiers"] as? Int ?? 0
        var flags = ExtensionDebuggerAPI.flags(modifiers)
        let special = (ExtensionDebuggerAPI.functionCharacters[code] ?? ExtensionDebuggerAPI.functionCharacters[name])
            .flatMap(UnicodeScalar.init).map { String(Character($0)) }
        if let special, special.unicodeScalars.first.map({ $0.value >= 0xF700 }) == true { flags.insert(.function) }
        let characters = special ?? (text.isEmpty ? (name.count == 1 ? name : "") : text)
        let plain = special ?? (parameters["unmodifiedText"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? characters.lowercased()
        guard let event = NSEvent.keyEvent(with: type == "keyUp" ? .keyUp : .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: characters, charactersIgnoringModifiers: plain,
                                           isARepeat: false, keyCode: keyCode) else {
            throw ExtensionDebuggerAPI.failure(-32000, "Unable to create the key event")
        }
        if type == "keyUp" { web.keyUp(with: event); return }
        // A key the page leaves alone comes back through the application, which knows this
        // one and drops it, short of every key monitor, Vane's shortcuts and the main menu.
        ExtensionDebuggerAPI.markSynthesized(event)
        web.keyDown(with: event)
        // AppKit turns ⌘ shortcuts into commands in its menus, which this event never
        // reaches; the commands Chrome's caller names stand in for them, once each.
        guard modifiers & 4 != 0 else { return }
        for command in (parameters["commands"] as? [String] ?? []).compactMap(ExtensionDebuggerAPI.editingCommand) {
            let selector = NSSelectorFromString(command + ":")
            if web.responds(to: selector) { web.perform(selector, with: nil) }
        }
    }
}
