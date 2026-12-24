import WebKit

/// Only frame handles, random document tokens and dirty flags cross the bridge.
/// Baselines stay in the document's isolated world and disappear with its process.
@MainActor final class DraftProtection: NSObject, WKScriptMessageHandler {
    static let world = WKContentWorld.vane
    static let messageName = "vanedraft"
    private weak var web: WKWebView?
    private var frames: [String: WKFrameInfo] = [:]
    private var mainToken: String?
    private var revision: UInt = 0
    /// The user has done something in the page. See `Tab.touched`.
    var used: () -> Void = {}

    static func install(on controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: world))
    }

    func bind(to web: WKWebView) { self.web = web }

    func reset() { web = nil; frames.removeAll(); mainToken = nil; revision &+= 1 }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let web, message.webView === web, let body = message.body as? [String: Any], let token = body["token"] as? String else { return }
        revision &+= 1
        if body["used"] as? Bool == true { used() }
        if body["gone"] as? Bool == true {
            frames.removeValue(forKey: token)
            if mainToken == token { mainToken = nil }
            return
        }
        if message.frameInfo.isMainFrame {
            // Reports from outgoing and incoming processes may interleave. Root
            // identity is confirmed by isolated queries; preserve child handles
            // until a probe proves that their frame/document has been replaced.
            mainToken = token
        } else {
            frames[token] = message.frameInfo
        }
    }

    private struct Snapshot: Decodable, Sendable {
        let token: String
        let dirty: Bool
        let children: Int
    }

    private enum Query: Sendable {
        case value(Snapshot), unavailable, detached
    }

    /// WebKit can fail or stop answering. A bounded probe releases the in-flight slot so
    /// the next sweep can retry; an error never becomes a cached permanent exemption.
    private final class Probe {
        var continuation: CheckedContinuation<Query, Never>?
        var timeout: Task<Void, Never>?
        func finish(_ value: Query) {
            guard let continuation else { return }
            self.continuation = nil
            timeout?.cancel(); timeout = nil
            continuation.resume(returning: value)
        }
    }

    private func snapshot(_ web: WKWebView, frame: WKFrameInfo?) async -> Query {
        await withCheckedContinuation { continuation in
            let probe = Probe()
            probe.continuation = continuation
            probe.timeout = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                probe.finish(.unavailable)
            }
            web.evaluateJavaScript("JSON.stringify(globalThis.__vaneDraft?.check())", in: frame, in: Self.world) { result in
                switch result {
                case .success(let raw):
                    guard let json = raw as? String,
                          let value = try? JSONDecoder().decode(Snapshot.self, from: Data(json.utf8)) else {
                        probe.finish(.unavailable)
                        return
                    }
                    probe.finish(.value(value))
                case .failure(let error):
                    let error = error as NSError
                    let detached = error.domain == WKError.errorDomain
                        && error.code == WKError.Code.javaScriptInvalidFrameTarget.rawValue
                    probe.finish(detached ? .detached : .unavailable)
                }
            }
        }
    }

    /// Missing/unregistered frames, changed documents and incomplete checks are uncertain.
    /// Count every frame's direct children to catch embedded frames whose script failed.
    func hasDraft(in web: WKWebView) async -> Bool {
        guard self.web === web else { return true }
        guard case .value(let root) = await snapshot(web, frame: nil), self.web === web,
              !root.dirty else { return true }
        guard root.token == mainToken else {
            // A late report from an outgoing document must not pin the new document
            // forever. The isolated query identifies the current root authoritatively.
            mainToken = root.token
            revision &+= 1
            return true
        }
        let version = revision
        let registered = frames
        var children = root.children
        var childCounts: [String: Int] = [:]
        var checked = 1
        for (token, frame) in registered where token != root.token {
            guard frame.webView === web else {
                if revision == version { frames.removeValue(forKey: token); revision &+= 1 }
                return true
            }
            let value: Snapshot
            switch await snapshot(web, frame: frame) {
            case .value(let checked): value = checked
            case .unavailable:
                // Keep live handles after transient errors/timeouts so the next pass
                // can query them again without waiting for another editing event.
                return true
            case .detached:
                if revision == version { frames.removeValue(forKey: token); revision &+= 1 }
                return true
            }
            guard value.token == token else {
                if revision == version { frames.removeValue(forKey: token); revision &+= 1 }
                return true
            }
            guard !value.dirty else { return true }
            children += value.children
            childCounts[token] = value.children
            checked += 1
        }
        guard children + 1 == checked, revision == version,
              case .value(let freshRoot) = await snapshot(web, frame: nil), freshRoot.token == root.token,
              !freshRoot.dirty, freshRoot.children == root.children, revision == version else { return true }
        // Every child document must still be the clean document sampled above after
        // the first asynchronous pass. Root-only revalidation misses frame edits.
        for (token, frame) in registered {
            guard case .value(let fresh) = await snapshot(web, frame: frame),
                  fresh.token == token, !fresh.dirty, fresh.children == childCounts[token],
                  revision == version else { return true }
        }
        guard case .value(let final) = await snapshot(web, frame: nil), final.token == root.token,
              !final.dirty, final.children == root.children, revision == version,
              self.web === web else { return true }
        return false
    }

    /// Runs in every frame of every page, so nothing here visits each element while a page
    /// is being built. `check()` walks the document when a tab is about to sleep; until then
    /// a control only needs its baseline taken before the user's work reaches it.
    static let script = #"""
    (() => {
      if (globalThis.__vaneDraft) return;
      const token = Array.from(crypto.getRandomValues(new Uint32Array(4)), n => n.toString(16)).join('-');
      // Element -> its record. Weak: a control the page removes is let go.
      const baselines = new WeakMap();
      // The records an edit event reached. A page's own writes into a control it then
      // removed are not the user's work. `pin` holds a control until it has been compared
      // after its removal; from then on only the page keeps it, or every composer a mail
      // tab ever sent from would stay with its whole detached tree.
      const edited = new Set();
      // An edited, removed control the page has let go of: still the user's work.
      let lost = false;
      let last = null;
      // The user clicked, typed, dropped or pasted something here: real input only.
      let used = false;
      let alive = true;
      const ignored = new Set(['hidden','submit','button','reset','image']);
      function kind(e, editing) {
        if (e.localName === 'textarea') return 'value';
        if (e.localName === 'input' && !ignored.has(e.type)) {
          if (e.type === 'checkbox' || e.type === 'radio') return 'checked';
          return 'value';
        }
        // isContentEditable computes style. Only an attribute or designMode can start an
        // editing host, so plain elements never pay for it. A host made editable by
        // -webkit-user-modify alone is admitted by its first edit (beforeinput), instead.
        if ((editing || e.hasAttribute('contenteditable') || document.designMode === 'on') &&
            e.isContentEditable && !e.parentElement?.isContentEditable) return 'html';
        return null;
      }
      const value = (e, k) => k === 'html' ? e.innerHTML : k === 'checked' ? e.checked : e.value;
      function remember(e, editing) {
        const known = baselines.get(e);
        if (known) return known;
        const k = kind(e, editing);
        if (!k) return null;
        // Standard controls expose their initial state even after script-driven edits. It
        // is copied, not read later: React moves defaultValue along with every keystroke.
        const initial = k === 'html' ? e.innerHTML : k === 'checked' ? e.defaultChecked : e.defaultValue;
        const baseline = {ref:new WeakRef(e), pin:null, kind:k, initial};
        baselines.set(e, baseline);
        return baseline;
      }
      function mark(event, beforeEdit) {
        for (const e of event.composedPath()) if (e instanceof Element && !edited.has(baselines.get(e))) {
          const known = baselines.has(e), baseline = remember(e, true);
          if (!baseline) continue;
          if (baseline.kind === 'html') {
            // Editor frameworks hydrate saved content asynchronously. Freeze the
            // markup at the first editing intent, before the browser changes it.
            if (beforeEdit) baseline.initial = e.innerHTML;
            // Already changed and never seen before: nothing to compare with, so it is work.
            else if (!known) baseline.initial = null;
          }
          baseline.pin = e;
          edited.add(baseline);
        }
      }
      const changed = (e, b) => value(e, b.kind) !== b.initial;
      // Edits report a held state: an edited editor counts as dirty without re-serialising
      // it on every key. Only check(), before the tab sleeps, compares its markup.
      function dirty(full) {
        let result = false;
        for (const b of edited) {
          const e = b.ref.deref();
          if (!e) { edited.delete(b); lost = true; continue; }
          const removed = !e.isConnected;
          if (!removed) b.pin = e;
          if (!full && b.kind === 'html' && !(removed && b.pin)) { result = true; continue; }
          if (changed(e, b)) { result = true; if (removed) b.pin = null; }
          else if (removed) { b.pin = null; edited.delete(b); }
        }
        return result || lost;
      }
      function send(event) {
        if (!alive) return;
        if (event?.type === 'input' || event?.type === 'change') mark(event, false);
        const current = dirty();
        if (current === last) return;
        last = current;
        webkit.messageHandlers.vanedraft.postMessage({token, dirty:current, used});
      }
      function scan(root) {
        let result = false;
        for (const e of root.childElementCount ? root.querySelectorAll('*') : []) {
          if (e.shadowRoot) {
            watch(e.shadowRoot);   // attached since the last capture, with nothing to report it
            if (scan(e.shadowRoot)) result = true;
          }
          const b = remember(e);
          if (edited.has(b)) continue;
          // An untouched editor may still be hydrating: its baseline follows it.
          if (b?.kind === 'html') b.initial = e.innerHTML;
          else if (b && changed(e, b)) result = true;
        }
        return result;
      }
      const before = event => { if (alive) mark(event, true); };
      // Capture on the window, from document start: ahead of the page's own handlers.
      // Adding a listener twice does nothing; document.open() removes them all.
      function edits(target) {
        target.addEventListener('beforeinput', before, true);
        target.addEventListener('input', send, true);
        target.addEventListener('change', send, true);
      }
      function listen() {
        edits(window);
        document.addEventListener('reset', reset, true);
        addEventListener('pagehide', hide);
        addEventListener('pageshow', show);
        for (const type of ['mousedown', 'click', 'keydown', 'input', 'change', 'drop', 'paste']) addEventListener(type, use, true);
      }
      // A page can fill a control with no edit event (a date picker, an emoji button) and
      // move its default too, so baselines are taken soon after controls appear. WebKit
      // finds them. Delivering a record per parsed node is itself most of the cost, so the
      // observer only says that something changed, then stays off until the next capture.
      let soon = null, later = null;
      function watch(root) {
        // Its own listeners too: an event a component dispatches may not leave its root.
        if (root !== document) edits(root);
        observer.observe(root, {subtree:true, childList:true, attributes:true, attributeFilter:['contenteditable']});
      }
      function capture(root, deep) {
        watch(root);
        for (const e of root.querySelectorAll('input,textarea,[contenteditable]')) remember(e);
        if (!deep) return;
        for (const e of root.querySelectorAll('*')) if (e.shadowRoot) capture(e.shadowRoot, true);
      }
      function plan() {
        if (!alive) return;
        // Timers, not frames: a hidden page gets no frames.
        soon ??= setTimeout(() => { soon = null; listen(); capture(document, false); send(); }, 50);
        // ponytail: no selector finds a shadow host, so this one visits every element, at
        // most once a second. A shadow control filled sooner than that by script is missed.
        later ??= setTimeout(() => { later = null; capture(document, true); send(); }, 1000);
      }
      const observer = new MutationObserver(() => { observer.disconnect(); plan(); });
      // Reset is explicit abandonment. A submit event alone does not establish
      // remote save success; completed navigation gets a fresh document/baseline.
      function reset(event) {
        queueMicrotask(() => {
          if (event.isTrusted && !event.defaultPrevented) {
            for (const e of [...document.querySelectorAll('input,textarea'), ...[...edited].map(b => b.ref.deref())]) {
              if (e?.form !== event.target) continue;
              const b = remember(e);
              if (b) b.initial = value(e, b.kind);
            }
          }
          send();
        });
      }
      function hide() {
        alive = false;
        clearTimeout(soon); clearTimeout(later);
        soon = later = null;
        observer.disconnect();
        webkit.messageHandlers.vanedraft.postMessage({token, gone:true});
      }
      // Reports with `plan`, by when Vane knows this document is back.
      function show() { alive = true; last = null; plan(); }
      // Not a shortcut of Vane's, which some pages are offered first.
      function use(event) {
        if (used || !event.isTrusted || event.type === 'keydown' && event.metaKey) return;
        used = true;
        last = null;
        send();
        // WebKit asks a page's frames before it closes only when the page itself has a leave
        // handler. One that does nothing, for a frame of the same site: it lets no other
        // object. The page's own function, or it would keep this frame after its removal.
        if (window !== top) try { top.addEventListener('beforeunload', top.__vaneDraft.leave); } catch {}
      }
      globalThis.__vaneDraft = {check:() => {
        if (!alive) throw new Error('retired document');
        const page = scan(document), held = dirty(true);
        return {token, dirty:page || held, children:window.length};
      }, leave() {}, held:() => [...edited].filter(b => b.pin).length};
      listen();
      plan();
      send();
    })();
    """#
}
