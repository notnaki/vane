import Foundation

/// The look every page Vane draws itself shares — error, https-only, view source, sign-in
/// return — so the rare ones don't fall back to an unstyled text blob.
package enum PageStyle {
    package static let css = """
    :root {
      color-scheme: light dark;
      --bg: #ffffff; --fg: #1c1c1e; --dim: #6b6b70;
      --line: #e3e3e6; --card: #f7f7f8;
      --accent: #0a6cff; --accent-fg: #ffffff;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #16171a; --fg: #ececf0; --dim: #9a9aa2;
        --line: #2c2d32; --card: #1e1f23;
        --accent: #3b86ff; --accent-fg: #08131f;
      }
    }
    html, body { height: 100%; }
    body {
      margin: 0; background: var(--bg); color: var(--fg);
      font: 15px/1.55 -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
      display: flex; align-items: center; justify-content: center;
      padding: 32px; box-sizing: border-box;
    }
    main { max-width: 30rem; width: 100%; }
    h1 { font-size: 1.6rem; line-height: 1.25; margin: 0 0 .6rem; letter-spacing: -.02em; }
    p { margin: 0 0 1.25rem; color: var(--dim); }
    .url {
      display: block; background: var(--card); border: 1px solid var(--line);
      border-radius: 8px; padding: .6rem .75rem; margin: 0 0 1.5rem;
      font: 12px/1.5 ui-monospace, SFMono-Regular, Menlo, monospace;
      color: var(--fg); word-break: break-all;
    }
    button {
      font: inherit; font-weight: 500; color: var(--accent-fg);
      background: var(--accent); border: 0; border-radius: 8px;
      padding: .5rem 1.1rem; cursor: pointer;
    }
    button:active { opacity: .8; }
    """
}

/// The page a tab shows when a load fails. WebKit hands us an NSError and then leaves the
/// tab on whatever was there before (usually nothing), so without this a dead link is a
/// blank white rectangle with no explanation.
///
/// ponytail: one interpolated HTML string, no template file and no localization. The
/// upgrade path is a Resources bundle the day this needs translating.
@MainActor enum ErrorPage {

    /// Whether a failure is worth interrupting the user for.
    static func shouldShow(_ error: Error) -> Bool {
        let e = error as NSError
        switch (e.domain, e.code) {
        // -999: the load was replaced by another load, or the user hit stop. Every
        // redirect-heavy site produces these; they are bookkeeping, not failures.
        case (NSURLErrorDomain, NSURLErrorCancelled): return false
        // 102 "frame load interrupted": what a navigation that turned into a download
        // looks like from here. 204: the response was handled elsewhere.
        case ("WebKitErrorDomain", 102), ("WebKitErrorDomain", 204): return false
        default: return true
        }
    }

    /// The page itself (wording, markup and the offline Snake game) is VaneTools'
    /// `ErrorPageContent`, reached through `ToolsHooks` once per failed load, never per frame.
    static func html(for error: Error, url: URL?) -> String { ToolsHooks.errorPageHTML(error, url) }
}
