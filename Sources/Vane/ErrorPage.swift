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

    /// Plain language for the failure, in the words a person would use to describe it.
    /// Split out from `html` so it can be asserted without rendering anything.
    static func summary(for error: Error) -> (title: String, detail: String) {
        let e = error as NSError
        guard e.domain == NSURLErrorDomain else {
            return ("This page didn’t load", e.localizedDescription)
        }
        switch e.code {
        case NSURLErrorNotConnectedToInternet:
            return ("You’re offline", "This Mac isn’t connected to the internet. Check Wi-Fi and try again.")
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return ("Can’t find that server", "No computer answers to that name. The address may be misspelled, or the site may no longer exist.")
        case NSURLErrorCannotConnectToHost:
            return ("Connection refused", "The server is reachable but turned the connection away. It may be down, or nothing may be listening on that port.")
        case NSURLErrorTimedOut:
            return ("The server took too long", "It never answered. It may be overloaded, or something on the network may be dropping the connection.")
        case NSURLErrorNetworkConnectionLost:
            return ("The connection dropped", "The network went away mid-request.")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired:
            return ("The secure connection failed", "Vane couldn’t verify this site’s identity, so it stopped rather than send your data to it. This is either a broken certificate or someone in the way.")
        case NSURLErrorUnsupportedURL:
            return ("Vane can’t open that address", "Nothing here knows how to handle this kind of link.")
        case NSURLErrorHTTPTooManyRedirects:
            return ("The site keeps redirecting", "It sent Vane in a loop and never arrived at a page.")
        case NSURLErrorBadServerResponse:
            return ("The server answered with nonsense", "What came back wasn’t a response Vane could read.")
        case NSURLErrorFileDoesNotExist, NSURLErrorResourceUnavailable:
            return ("That file isn’t there", "The address points at something that doesn’t exist.")
        case NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed:
            return ("The network refused the request", "This connection isn’t allowed to reach that address.")
        default:
            return ("This page didn’t load", e.localizedDescription)
        }
    }

    static func html(for error: Error, url: URL?) -> String {
        let (title, detail) = summary(for: error)
        let e = error as NSError
        let shown = url?.absoluteString ?? ""
        let code = "\(e.domain) \(e.code)"
        let offline = e.domain == NSURLErrorDomain && e.code == NSURLErrorNotConnectedToInternet
        return """
        <!doctype html>
        <html><head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(Export.escape(title))</title>
        <style>
        \(PageStyle.css)
          \(offline ? snakeStyle : "")
          .code { margin-top: 1.75rem; font-size: 11px; color: var(--dim);
                  font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
        </style>
        </head><body><main>
          <h1>\(Export.escape(title))</h1>
          <p>\(Export.escape(detail))</p>
          \(shown.isEmpty ? "" : "<code class=\"url\">\(Export.escape(shown))</code>")
          <button onclick="location.reload()">Try Again</button>
          \(offline ? snakeGame : "")
          <div class="code">\(Export.escape(code))</div>
        </main></body></html>
        """
    }

    /// Snake, for the offline page only: something to do while the Wi-Fi comes back, the way
    /// Chrome has its dinosaur. Space starts, arrows or WASD steer, walls and your own tail end
    /// it, and it speeds up as you eat. When the connection comes back the page reloads itself,
    /// or after the game in progress ends.
    ///
    /// The game steps on a fixed tick; drawing runs on animation frames and slides the body
    /// between cells, so the snake glides instead of jumping. Frames only run while playing.
    ///
    /// ponytail: inline canvas, no assets. Best score is in memory only: the page runs at the
    /// failed site's origin, so localStorage would write into that site.
    /// No backslashes below: this is a Swift literal.
    private static let snakeStyle = """
          :root { --food: #ff6a3d; }
          @media (prefers-color-scheme: dark) { :root { --food: #ff7d55; } }
          .board { position: relative; margin-top: 2rem; }
          #snake { display: block; width: 100%; height: auto; border: 1px solid var(--line);
                   border-radius: 12px; cursor: pointer; }
          .msg { position: absolute; inset: 0; display: flex; align-items: center; gap: .4em;
                 justify-content: center; color: var(--dim); font-size: 13px; pointer-events: none;
                 transition: opacity .2s; }
          kbd { font: 500 11px ui-monospace, SFMono-Regular, Menlo, monospace; color: var(--fg);
                background: var(--bg); border: 1px solid var(--line); border-bottom-width: 2px;
                border-radius: 5px; padding: 1px 6px; }
          .hud { display: flex; justify-content: flex-end; gap: 1.25em; margin-top: .5rem;
                 font: 500 11px ui-monospace, SFMono-Regular, Menlo, monospace; color: var(--dim);
                 letter-spacing: .08em; }
          .hud b { color: var(--fg); font-weight: 500; }
          .shake { animation: shake .35s; }
          @keyframes shake { 20% { transform: translateX(-5px); } 40% { transform: translateX(5px); }
                             60% { transform: translateX(-3px); } 80% { transform: translateX(2px); } }
          @media (prefers-reduced-motion: reduce) { .shake { animation: none; } }
    """

    private static let snakeGame = """
          <div class="board">
            <canvas id="snake" aria-label="Snake game"></canvas>
            <div class="msg" id="msg"></div>
          </div>
          <div class="hud" id="hud"></div>
          <script>
          (() => {
            const c = document.getElementById('snake'), g = c.getContext('2d');
            const board = c.parentElement, msg = document.getElementById('msg'),
                  hudEl = document.getElementById('hud');
            const S = 20, W = 24, H = 10, r = devicePixelRatio || 1;
            c.width = W * S * r; c.height = H * S * r; g.scale(r, r);
            const css = n => getComputedStyle(document.documentElement).getPropertyValue(n).trim();
            const still = matchMedia('(prefers-reduced-motion: reduce)').matches;
            const h1 = document.querySelector('h1'), title = h1.textContent;
            let best = 0, back = false, state = 'idle', frame = 0, last = 0, t = 1;
            let snake, prev, grew, dir, next, food, foodAt = 0, score = 0;
            const tick = () => Math.max(65, 120 - score * 3);
            const pad = n => String(n).padStart(5, '0');
            const hud = () => { hudEl.innerHTML = (best ? '<span>HI ' + pad(best) + '</span>' : '') +
                                                  '<b>' + pad(score) + '</b>'; };
            const say = html => { msg.innerHTML = html; msg.style.opacity = html ? 1 : 0; };
            const hit = (p, list) => list.some(q => q.x === p.x && q.y === p.y);
            const place = () => {
              if (snake.length >= W * H) { food = null; return; }
              do food = { x: Math.random() * W | 0, y: Math.random() * H | 0 }; while (hit(food, snake));
              foodAt = performance.now();
            };
            const reset = () => {
              snake = [4, 3, 2, 1].map(x => ({ x, y: 5 }));
              prev = snake.map(p => ({ x: p.x - 1, y: p.y })); grew = false;
              dir = next = { x: 1, y: 0 }; score = 0; t = 1; place();
            };
            const step = () => {
              dir = next;
              const h = { x: snake[0].x + dir.x, y: snake[0].y + dir.y };
              const eat = food && h.x === food.x && h.y === food.y;
              if (h.x < 0 || h.y < 0 || h.x >= W || h.y >= H || hit(h, eat ? snake : snake.slice(0, -1)))
                return die();
              prev = snake; grew = eat; snake = [h, ...snake];
              if (eat) { score++; hud(); place(); } else snake.pop();
            };
            const die = () => {
              state = 'over'; t = 1; best = Math.max(best, score); hud();
              board.classList.remove('shake'); void board.offsetWidth; board.classList.add('shake');
              say('Game over · <kbd>Space</kbd> to try again');
              if (back) setTimeout(() => { if (back && state === 'over') location.reload(); }, 1500);
            };
            const loop = now => {
              frame = 0;
              if (state === 'play') {
                if (now - last > 4 * tick()) last = now - tick(); // after a stall, don't replay missed steps
                while (state === 'play' && now - last >= tick()) { last += tick(); step(); }
                if (state === 'play') t = Math.max(0, Math.min(1, (now - last) / tick()));
              }
              draw(now);
              if (state === 'play' || now - foodAt < 300) frame = requestAnimationFrame(loop);
            };
            const kick = () => { if (!frame) frame = requestAnimationFrame(loop); };
            const run = () => { state = 'play'; say(''); last = performance.now() - t * tick(); kick(); };
            const start = () => { reset(); hud(); run(); };
            const pause = () => { if (state === 'play') { state = 'paused'; say('Paused · <kbd>Space</kbd> to continue'); } };
            const lerp = (a, b, k) => ({ x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k });
            const px = p => ({ x: p.x * S + S / 2, y: p.y * S + S / 2 });
            const dot = (p, rad) => { g.beginPath(); g.arc(p.x, p.y, rad, 0, Math.PI * 2); g.fill(); };
            const draw = now => {
              g.clearRect(0, 0, W * S, H * S);
              g.fillStyle = css('--line');
              for (let x = 0; x < W; x++) for (let y = 0; y < H; y++) g.fillRect(x * S + S / 2 - 1.25, y * S + S / 2 - 1.25, 2.5, 2.5);
              if (food) {
                // A frame's timestamp can predate place(), so clamp both ends.
                const k = still ? 1 : Math.max(0, Math.min(1, (now - foodAt) / 250)), e = 1 - (1 - k) ** 3, f = px(food);
                g.fillStyle = g.shadowColor = css('--food'); g.shadowBlur = 12 * e;
                dot(f, S * 0.26 * e); g.shadowBlur = 0;
              }
              // The body runs from the sliding head through the cells it has settled in to the
              // sliding tail, so corners stay square while the ends move.
              const m = prev.length;
              const P = [lerp(prev[0], snake[0], t), ...prev.slice(0, grew ? m : m - 1)];
              if (!grew && m > 1) P.push(lerp(prev[m - 1], prev[m - 2], t));
              const Q = P.map(px), color = css(state === 'over' ? '--dim' : '--accent');
              g.strokeStyle = g.fillStyle = color; g.lineCap = g.lineJoin = 'round';
              for (let i = Q.length - 1; i > 0; i--) {
                g.lineWidth = S * (0.42 + 0.3 * (1 - i / Q.length));
                g.beginPath(); g.moveTo(Q[i].x, Q[i].y); g.lineTo(Q[i - 1].x, Q[i - 1].y); g.stroke();
              }
              const hd = Q[0], side = { x: -dir.y, y: dir.x };
              dot(hd, S * 0.42);
              for (const s of [-1, 1]) {
                const o = { x: dir.x * S * 0.14 + side.x * s * S * 0.2, y: dir.y * S * 0.14 + side.y * s * S * 0.2 };
                const eye = { x: hd.x + o.x, y: hd.y + o.y };
                g.fillStyle = css('--bg'); dot(eye, S * 0.13);
                g.fillStyle = css('--fg'); dot({ x: eye.x + dir.x * S * 0.05, y: eye.y + dir.y * S * 0.05 }, S * 0.065);
              }
            };
            const keys = { ArrowUp: [0, -1], ArrowDown: [0, 1], ArrowLeft: [-1, 0], ArrowRight: [1, 0],
                           w: [0, -1], s: [0, 1], a: [-1, 0], d: [1, 0] };
            const go = () => { if (state === 'paused') run(); else if (state !== 'play') start(); };
            addEventListener('keydown', e => {
              if (e.metaKey || e.ctrlKey || e.altKey) return;
              if (e.key === ' ' && e.target instanceof HTMLButtonElement) return; // Space presses the button
              if (e.key === ' ') { e.preventDefault(); go(); return; }
              const k = keys[e.key.length === 1 ? e.key.toLowerCase() : e.key];
              if (!k || state !== 'play') return;
              e.preventDefault();
              if (k[0] !== -dir.x || k[1] !== -dir.y) next = { x: k[0], y: k[1] };
            });
            c.addEventListener('click', go);
            addEventListener('blur', pause);
            document.addEventListener('visibilitychange', () => { if (document.hidden) pause(); });
            matchMedia('(prefers-color-scheme: dark)').addEventListener('change', kick);
            addEventListener('online', () => {
              if (state !== 'play' && state !== 'paused') return location.reload();
              back = true; h1.textContent = 'You’re back online';
            });
            addEventListener('offline', () => { back = false; h1.textContent = title; });
            reset(); food = { x: W - 5, y: 5 }; // idle frame: keep the food clear of the message
            hud(); say('Press <kbd>Space</kbd> to play Snake'); kick();
          })();
          </script>
    """
}
