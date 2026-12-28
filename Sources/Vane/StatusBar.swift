import SwiftUI
import WebKit

/// The url under the pointer, in a small capsule at the bottom-left of the page card — the
/// status bar every browser has and Arc keeps. Ordinary hover waits `Look.statusDelay`;
/// holding an opening modifier shows the destination and action immediately.
enum StatusBar {
    static let messageName = "vanehover"
    /// Isolated, so a page cannot post a spoofed destination or see the handler.
    @MainActor static let world = WKContentWorld.vane

    /// Posts the hovered link's absolute href, or "" when the pointer leaves a link, leaves
    /// the page, or presses a button (a click is a navigation, and the bar has nothing more
    /// to say about it). Capturing listeners on the document, so a page that stops
    /// propagation on its own anchors still reports them. Idempotent: WebKit re-runs user
    /// scripts on back/forward cache restores.
    struct Hover: Equatable {
        var url: String
        var target: LinkInteraction.Target = .main
    }

    static let script = """
    (function () {
      // document.open() removes the listeners and runs this again; see `PageFocus.script`.
      if (window.__vaneHover) return window.__vaneHover();
      var last = null, under = null;
      function frameNamed(root, name) {
        try {
          var frame = root.frames[name];
          if (frame && frame.window === frame) return true;
        } catch (e) {}
        for (var i = 0; i < root.frames.length; i++) {
          if (frameNamed(root.frames[i], name)) return true;
        }
        return false;
      }
      function target(a) {
        var base = document.querySelector('base[target]');
        var name = (a.getAttribute('target') || (base && base.getAttribute('target')) || '_self');
        var lower = name.toLowerCase();
        if (lower === '_blank') return 'newWindow';
        if (lower === '_self' || lower === '_top' || lower === '_parent' || name === window.name)
          return 'main';
        return frameNamed(window, name) ? 'subframe' : 'newWindow';
      }
      function send(a) {
        try {
          // An SVG link's href is an object.
          var url = a && (typeof a.href === 'string' ? a.href : new URL(a.href.baseVal, a.baseURI).href);
          var body = a ? {url: url, target: target(a)} : '';
          var key = JSON.stringify(body);
          if (key === last) return;
          last = key;
          webkit.messageHandlers.\(messageName).postMessage(body);
        } catch (e) {}
      }
      // The nearest link, out through the web components around it.
      function link(el) {
        for (; el; el = el.getRootNode().host) {
          // `*|href`: an SVG link named by `xlink:href` alone has no plain `href`.
          var a = el.closest && el.closest('a[href], area[href], a[*|href]');
          if (a) return a;
        }
        return null;
      }
      function over(e) {
        var path = e.composedPath();
        // Moves inside a component never reach the document, so its root listens as well.
        path.forEach(function (node) { if (node instanceof ShadowRoot) moves(node); });
        under = link(path[0]);
        if (under) send(under);
      }
      function out(e) {
        var a = link(e.composedPath()[0]);
        if (!a) return;
        var to = link(e.relatedTarget);
        if (to !== a) send(to);
      }
      // Refresh a dynamically changed href/target while the pointer stays over the link.
      function key() {
        send(under && under.matches(':hover') ? under : document.querySelector('a[href]:hover, area[href]:hover, a[*|href]:hover'));
      }
      function moves(root) {
        root.addEventListener('mouseover', over, true);
        root.addEventListener('mouseout', out, true);
      }
      function none() { send(null); }
      window.__vaneHover = function () {
        moves(document);
        document.addEventListener('keydown', key, true);
        document.addEventListener('mousedown', none, true);
        window.addEventListener('scroll', none, true);
        window.addEventListener('pagehide', none);
        window.addEventListener('blur', none);
      };
      window.__vaneHover();
    })();
    """

    nonisolated static func hover(from body: Any) -> Hover? {
        if let raw = body as? String, !raw.isEmpty { return Hover(url: raw) }
        guard let body = body as? [String: Any], let raw = body["url"] as? String,
              !raw.isEmpty, let target = body["target"] as? String,
              let destination = LinkInteraction.Target(rawValue: target) else { return nil }
        return Hover(url: raw, target: destination)
    }

    /// "wiki/T%C3%BCrkiye" as "wiki/Türkiye", as Chrome and Safari show it. Only letters: a space,
    /// a slash or an invisible character stays escaped, so no address can pass for another.
    nonisolated static func readable(_ address: String) -> String {
        // Nobody reads an address this long, and a `data:` one can be megabytes.
        guard address.utf8.count <= 4096 else { return address }
        return address.replacing(/(?:%[89A-Fa-f][0-9A-Fa-f])+/) { run -> String in
            let escaped = String(run.output)
            guard let text = escaped.removingPercentEncoding else { return escaped }
            return text.unicodeScalars.map { scalar -> String in
                // Thai writes some marks that are neither letters nor of a combining class.
                let isLetter = scalar.properties.isAlphabetic || scalar.properties.generalCategory == .nonspacingMark
                    || scalar.properties.canonicalCombiningClass != .notReordered
                return isLetter && !scalar.properties.isDefaultIgnorableCodePoint ? String(scalar)
                    : String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
            }.joined()
        }
    }

    /// What the capsule shows for a url. The `https://` every link has is dropped, the way
    /// Chrome and Arc drop it; `http://` stays, because a plain-http link is worth seeing.
    /// A bare `/` path goes too. Anything longer than `max` never elides the end of the host —
    /// that is where the registrable domain is, so a long lookalike subdomain cannot push it
    /// out of sight. As in the address pill (`FadingHost`), an overlong host loses its start;
    /// otherwise the whole host stays and the path keeps its head and tail around an ellipsis.
    nonisolated static func display(_ raw: String, max: Int = Look.statusMaxChars) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("https://") { s = String(s.dropFirst(8)) }
        if s.hasSuffix("/"), s.filter({ $0 == "/" }).count == (s.hasPrefix("http://") ? 3 : 1) {
            s = String(s.dropLast())
        }
        s = readable(s)
        guard s.count > max, max >= 8 else { return s }
        guard URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.host != nil else {
            let head = (max - 1) * 3 / 5
            let tail = max - 1 - head
            return String(s.prefix(head)) + "…" + String(s.suffix(tail))
        }
        // `https://` is already gone; any other scheme (`http://`) is shown and kept whole.
        let lead = s.prefix { $0.isLetter || $0.isNumber || "+-.".contains($0) }
        let scheme = s.dropFirst(lead.count).hasPrefix("://") ? String(lead) + "://" : ""
        let rest = s.dropFirst(scheme.count)
        let authority = String(rest.prefix { !"/?#".contains($0) })
        let path = rest.dropFirst(authority.count)
        let budget = max - scheme.count - authority.count - 1
        // Too long to show whole even with no path: keep the end of the host, drop the rest.
        guard budget >= 2 else {
            let shown = scheme.count + 8 <= max ? scheme : ""
            return shown + "…" + String(authority.suffix(max - shown.count - 1))
        }
        let head = budget / 2
        return scheme + authority + String(path.prefix(head)) + "…" + String(path.suffix(budget - head))
    }

    /// An address reads from the left, also one with Hebrew or Arabic letters in it.
    nonisolated static func leftToRight(_ address: String) -> String { "\u{200E}" + address }
    /// `display`'s text up to the end of the host, and the path after it.
    nonisolated static func parts(_ raw: String) -> (host: String, path: String) {
        let shown = display(raw)
        guard URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.host != nil else { return ("", shown) }
        let start = shown.range(of: "://")?.upperBound
        let host = shown[((shown.hasPrefix("http://") ? start : nil) ?? shown.startIndex)...]
        let end = host.firstIndex { "/?#".contains($0) } ?? shown.endIndex
        return (String(shown[..<end]), String(shown[end...]))
    }
}

/// A link's address in a narrow pane: the path gives way first, then the start of the host, never its end.
struct LinkAddress: View {
    let url: String
    var body: some View {
        let (host, path) = StatusBar.parts(url)
        HStack(spacing: 0) {
            if !host.isEmpty { Text(StatusBar.leftToRight(host)).truncationMode(.head).layoutPriority(1) }
            if !path.isEmpty { Text(StatusBar.leftToRight(path)).truncationMode(.tail) }
        }
        .lineLimit(1)
    }
}

/// The bottom-left capsule, including an immediate explanation while modifiers are held.
struct StatusBarView: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @ObservedObject var tab: Tab
    @ObservedObject private var batterySaver = BatterySaver.shared
    @State private var shown: StatusBar.Hover?
    @State private var pending: Task<Void, Never>?
    @State private var modifiers: NSEvent.ModifierFlags = []
    @State private var modifierMonitor: Any?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Not `@AppStorage`: see `ScreenPref`.
    @ScreenPref(LinkInteraction.Preferences.littleKey) private var littleLinks = true
    @ScreenPref(LinkInteraction.Preferences.shiftKey) private var shiftPeek = true
    @ScreenPref(Peek.prefKey) private var automaticPeek = true

    private var preferences: LinkInteraction.Preferences {
        .init(littleLinks: littleLinks, shiftPeek: shiftPeek, automaticPeek: automaticPeek)
    }

    private func hint(for hover: StatusBar.Hover) -> String? {
        guard let url = URL(string: hover.url) else { return nil }
        return LinkInteraction.hint(to: url, context: tab.linkContext(target: hover.target),
                                    modifiers: modifiers, preferences: preferences)
    }

    private var motion: Animation? {
        reduceMotion || batterySaver.isActive ? nil : Look.statusFade
    }

    var body: some View {
        // A ZStack, not a Group: Group hands `.animation` to each child, so the pill's
        // insertion had no animated container and just appeared.
        ZStack(alignment: .bottomLeading) {
            if let shown {
                let suffix = hint(for: shown)
                let fullSplit = suffix == " in Split View" && tab.linkSplitIsFull?() == true
                HStack(spacing: 0) {
                    if suffix != nil {
                        Text(fullSplit ? "Cannot open " : "Open ")
                            .foregroundStyle(BarInk.text).fixedSize()
                    }
                    Group {
                        if suffix == nil { LinkAddress(url: shown.url) }
                        else { Text(StatusBar.leftToRight(StatusBar.readable(shown.url))).lineLimit(1).truncationMode(.middle) }
                    }
                        .fontWeight(suffix == nil ? .regular : .semibold)
                        .foregroundStyle(suffix == nil || Look.mac ? BarInk.text : .white)
                    if let suffix {
                        Text(suffix + (fullSplit ? " (4 panes maximum)" : ""))
                            .foregroundStyle(BarInk.text).fixedSize()
                    }
                }
                .font(Look.small)
                .padding(.horizontal, Look.rowInset)
                .frame(height: Look.statusHeight)
                // Mac style: Liquid Glass and the system's ink.
                .floatingSurface(.capsule) {
                    $0.floatingGround(.capsule, fill: chromeTheme.bubble)
                        .overlay { Capsule().strokeBorder(Look.barStroke, lineWidth: 1) }
                }
                .transition(.opacity.combined(with: .scale(0.94, anchor: .bottomLeading))
                    .combined(with: .offset(y: 3)))
            }
        }
        // Only the pill's arrival and departure animate; a modifier rewriting the sentence is instant.
        .animation(motion, value: shown == nil)
        .vaneMotionPolicy()
        .onChange(of: tab.hoveredLink, initial: true) { _, link in schedule(link) }
        .onChange(of: modifiers) { _, _ in schedule(tab.hoveredLink) }
        .onAppear {
            modifiers = NSEvent.modifierFlags
            modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                modifiers = event.modifierFlags
                return event
            }
        }
        .onDisappear {
            pending?.cancel()
            shown = nil
            if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
            modifierMonitor = nil
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func schedule(_ link: StatusBar.Hover?) {
        pending?.cancel()
        // The bar of a tab being shared says it: this would lie over the shared page.
        guard let link, TabShares.shared.bar(on: tab)?.source !== tab else { shown = nil; return }
        if shown != nil || hint(for: link) != nil { shown = link; return }
        pending = Task {
            try? await Task.sleep(for: .seconds(Look.statusDelay))
            guard !Task.isCancelled else { return }
            shown = link
        }
    }
}

/// The two small things the address pill says about the page besides its host: that it is
/// not secure, and that it is zoomed. Pure rules, so they can be proved without a page.
package enum PillState {
    /// Arc shows nothing for a secure page and a warning for one that is not: plain http, a
    /// certificate the user clicked through, or a secure page that loaded insecure content.
    /// A page with no scheme (nothing loaded, about:, a file) is not "insecure" — there is
    /// no connection to speak of.
    nonisolated static func insecure(scheme: String?, onlySecureContent: Bool, trusted: Bool) -> Bool {
        switch scheme?.lowercased() {
        case "http":  return true
        case "https": return !onlySecureContent || !trusted
        default:      return false
        }
    }

    /// Which glyph: a broken lock for plain http, a warning for a secure page with a problem.
    nonisolated static func glyph(scheme: String?) -> String {
        scheme?.lowercased() == "http" ? "lock.slash" : "exclamationmark.triangle"
    }

    /// The zoom chip's label, or nil at 100 % — the pill is quiet until the page is not at
    /// its natural size. Rounded to whole percent so the ladder's 0.85 reads "85%".
    package nonisolated static func zoomLabel(_ level: Double) -> String? {
        guard level.isFinite, abs(level - 1) >= 0.005 else { return nil }
        return "\(Int((level * 100).rounded()))%"
    }

}
