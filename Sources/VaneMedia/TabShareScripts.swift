import WebKit
import vane

/// The page halves of tab sharing. Two scripts, because a share has two pages:
///
/// - `request` runs in the page that calls `getDisplayMedia` (Meet). It puts up Vane's
///   picker instead of WebKit's and turns what native sends back into real tracks: H.264
///   chunks into WebCodecs, into a `VideoTrackGenerator` track; PCM into an AudioWorklet,
///   into a `MediaStreamAudioDestinationNode` track. Window and Entire Screen still go to
///   WebKit's own `getDisplayMedia`, so the macOS picker answers those exactly as before.
/// - `tap` runs in every frame of every page, and does nothing but remember its audio
///   graph until the page is the one being shared with audio. Then it copies what the page
///   sends to its speakers into 20 ms PCM chunks for native, and that is the tab's audio:
///   only this page's sound, the way Chrome's tab audio is.
///
/// Both are the page's own scripts and are trusted with nothing: everything they post is
/// checked again in `TabShareService`.
@MainActor enum TabShareScripts {
    static let requestName = "vaneTabShare"
    static let tapName = "vaneTabAudio"
    static let gestureName = "vaneTabShareGesture"
    /// Page code cannot reach this world, so "the user just clicked" is not the page's to claim.
    static let gestureWorld = WKContentWorld.vane
    static let gestureEvent = "vane-tab-share-request"

    static let gesture = """
    addEventListener('\(gestureEvent)', () => {
      if (navigator.userActivation.isActive) webkit.messageHandlers.\(gestureName).postMessage(1);
    }, true);
    """

    /// The receiving page's mixer, one ring per sending audio graph, resampled to the
    /// track's rate. Written once and used two ways: as an AudioWorklet processor, and on
    /// the main thread under a ScriptProcessor when the page's CSP refuses a blob worklet.
    /// Drift between the sender's clock and ours is absorbed by dropping back to 80 ms
    /// whenever a ring gets more than 250 ms ahead.
    private static let mixer = """
    function VaneMix(rate) { this.rings = new Map(); this.rate = rate; this.now = 0; }
    VaneMix.prototype.push = function (m) {
      let s = this.rings.get(m.src);
      if (!s) { s = { l: new Float32Array(65536), r: new Float32Array(65536), w: 0, rd: 0, live: false }; this.rings.set(m.src, s); }
      s.step = m.sr / this.rate; s.at = this.now;
      const d = m.data, n = d.length >> 1;
      for (let i = 0; i < n; i++) { s.l[(s.w + i) & 65535] = d[2 * i] / 32768; s.r[(s.w + i) & 65535] = d[2 * i + 1] / 32768; }
      s.w += n;
      if (s.w - s.rd > m.sr * 0.25) s.rd = s.w - m.sr * 0.08;
      if (!s.live && s.w - s.rd >= m.sr * 0.04) s.live = true;
    };
    VaneMix.prototype.render = function (L, R, now) {
      this.now = now;
      for (const [key, s] of this.rings) {
        if (now - s.at > 5) { this.rings.delete(key); continue; }
        if (!s.live) continue;
        for (let i = 0; i < L.length; i++) {
          if (s.w - s.rd < 2) { s.live = false; break; }
          const p = Math.floor(s.rd), f = s.rd - p, a = p & 65535, b = (p + 1) & 65535;
          L[i] += s.l[a] + (s.l[b] - s.l[a]) * f;
          R[i] += s.r[a] + (s.r[b] - s.r[a]) * f;
          s.rd += s.step;
        }
      }
    };
    """

    /// Main frame only: `WKFrameInfo` cannot say whether a child frame was delegated
    /// `display-capture` by its parent's Permissions Policy, so a frame keeps WebKit's own
    /// `getDisplayMedia` rather than a guessed grant.
    static let request = """
    (() => {
      const handler = window.webkit && webkit.messageHandlers && webkit.messageHandlers.\(requestName);
      const devices = window.MediaDevices && MediaDevices.prototype;
      if (!isSecureContext || !handler || !devices || typeof devices.getDisplayMedia !== 'function') return;
      const post = handler.postMessage.bind(handler);
      const original = devices.getDisplayMedia;
      const fromBase64 = Uint8Array.fromBase64;
      const key = '__vaneTabShare_' + Array.from(crypto.getRandomValues(new Uint32Array(2)), n => n.toString(16)).join('');
      const shares = new Map(), systems = new Map(), asked = new Map();
      let requests = 0;
      \(mixer)
      const plain = value => { try { return value === undefined ? undefined : JSON.parse(JSON.stringify(value)); } catch (e) { return undefined; } };
      const denied = () => new DOMException('Permission denied', 'NotAllowedError');
      const blob = source => URL.createObjectURL(new Blob([source], { type: 'text/javascript' }));
      // A worklet a CSP refuses may never settle at all, rather than reject.
      const within = (ms, promise) => Promise.race([promise, new Promise((_, reject) => setTimeout(() => reject(new Error('timeout')), ms))]);

      // Chrome's rules for the call itself, before anything is shown.
      function check(options) {
        if (options === undefined || options === null) return;
        if (typeof options !== 'object') throw new TypeError("Failed to execute 'getDisplayMedia' on 'MediaDevices': The provided value is not of type 'DisplayMediaStreamOptions'.");
        if (options.video === false) throw new TypeError("Failed to execute 'getDisplayMedia' on 'MediaDevices': video must be requested");
        for (const kind of ['video', 'audio']) {
          const c = options[kind];
          if (!c || typeof c !== 'object') continue;
          if ('advanced' in c) throw new TypeError("Failed to execute 'getDisplayMedia' on 'MediaDevices': Advanced constraints are not supported");
          for (const name in c) {
            const v = c[name];
            if (v && typeof v === 'object' && ('min' in v || 'exact' in v)) throw new TypeError("Failed to execute 'getDisplayMedia' on 'MediaDevices': min and exact constraints are not supported");
          }
        }
      }

      // The tracks look like Chrome's: a tab is a 'browser' surface, and the user's Stop
      // ends them with an 'ended' event, which `stop()` by itself never fires.
      function dress(share, track, extra) {
        const own = { getSettings: track.getSettings.bind(track), getCapabilities: track.getCapabilities.bind(track),
                      stop: track.stop.bind(track), clone: track.clone.bind(track) };
        share.tracks.push({ track, stop: own.stop });
        Object.defineProperties(track, {
          label: { value: 'web-contents-media-stream://' + share.id, configurable: true },
          getSettings: { configurable: true, writable: true, value: ({ getSettings() {
            const s = own.getSettings();
            if (extra) Object.assign(s, extra, { width: share.width, height: share.height, frameRate: share.fps });
            return s;
          } }).getSettings },
          getCapabilities: { configurable: true, writable: true, value: ({ getCapabilities() {
            const c = own.getCapabilities();
            if (extra) c.displaySurface = 'browser';
            return c;
          } }).getCapabilities },
          stop: { configurable: true, writable: true, value: ({ stop() {
            const live = track.readyState === 'live';
            own.stop();
            if (live && share.tracks.every(t => t.track.readyState !== 'live')) end(share.id, true);
          } }).stop },
          clone: { configurable: true, writable: true, value: ({ clone() {
            const copy = own.clone();
            if (shares.has(share.id)) dress(share, copy, extra);
            return copy;
          } }).clone },
        });
      }

      // Video: WebCodecs into a VideoTrackGenerator, which WebKit has only in a worker; the
      // worker hands the track over. A page whose CSP refuses blob workers gets the decoder
      // on the main thread drawing into a canvas stream instead.
      const workerSource = `
        let decoder = null, writer = null;
        onmessage = ({ data: m }) => {
          if (m.start) {
            if (typeof VideoTrackGenerator !== 'function') { postMessage({ unsupported: 1 }); return; }
            const generator = new VideoTrackGenerator();
            writer = generator.writable.getWriter();
            postMessage({ track: generator.track }, [generator.track]);
          } else if (m.config) {
            if (!decoder || decoder.state === 'closed')
              decoder = new VideoDecoder({ output: f => writer.write(f).catch(() => f.close()), error: () => postMessage({ broken: 1 }) });
            decoder.configure(m.config);
          } else if (m.chunk) {
            if (decoder && decoder.state === 'configured') decoder.decode(new EncodedVideoChunk(m.chunk));
          } else if (m.end) {
            try { decoder && decoder.state !== 'closed' && decoder.close(); } catch (e) {}
            try { writer && writer.close(); } catch (e) {}
            close();
          }
        };`;

      function workerVideo(share) {
        return new Promise(resolve => {
          let worker;
          try { worker = new Worker(blob(workerSource)); } catch (e) { resolve(null); return; }
          // A CSP that refuses the worker says so in an event, not always as an error.
          const refused = e => { if (e.blockedURI === 'blob' || String(e.blockedURI).startsWith('blob:')) give(); };
          const give = () => { clearTimeout(timer); removeEventListener('securitypolicyviolation', refused); worker.terminate(); resolve(null); };
          const timer = setTimeout(give, 3000);
          addEventListener('securitypolicyviolation', refused);
          worker.onerror = give;
          worker.onmessage = ({ data }) => {
            if (data.track) {
              clearTimeout(timer);
              removeEventListener('securitypolicyviolation', refused);
              worker.onmessage = ({ data }) => { if (data.broken) share.configured = null; };
              share.video = {
                configure: config => worker.postMessage({ config }),
                decode: chunk => worker.postMessage({ chunk }, [chunk.data]),
                close: () => worker.postMessage({ end: 1 }),
              };
              resolve(data.track);
            } else if (data.unsupported) give();
          };
          worker.postMessage({ start: 1 });
        });
      }

      function canvasVideo(share) {
        const canvas = document.createElement('canvas');
        canvas.width = share.width; canvas.height = share.height;
        const context = canvas.getContext('2d');
        let decoder = null;
        share.video = {
          configure: config => {
            if (!decoder || decoder.state === 'closed') decoder = new VideoDecoder({
              output: frame => {
                if (canvas.width !== frame.displayWidth) canvas.width = frame.displayWidth;
                if (canvas.height !== frame.displayHeight) canvas.height = frame.displayHeight;
                context.drawImage(frame, 0, 0); frame.close();
              },
              error: () => { share.configured = null; },
            });
            decoder.configure(config);
          },
          decode: chunk => { if (decoder && decoder.state === 'configured') decoder.decode(new EncodedVideoChunk(chunk)); },
          close: () => { try { decoder && decoder.state !== 'closed' && decoder.close(); } catch (e) {} },
        };
        return canvas.captureStream(share.fps).getVideoTracks()[0];
      }

      // Audio: the mixer above, as a worklet if the CSP lets one load, else on the main thread.
      async function audioTrack(share, context) {
        if (context.state !== 'running') { try { await context.resume(); } catch (e) {} }
        const out = new MediaStreamAudioDestinationNode(context, { channelCount: 2 });
        try {
          await within(2000, context.audioWorklet.addModule(blob(`${VaneMix.toString()}
            VaneMix.prototype.push = ${VaneMix.prototype.push.toString()};
            VaneMix.prototype.render = ${VaneMix.prototype.render.toString()};
            registerProcessor('vane-tab-share-mix', class extends AudioWorkletProcessor {
              constructor() { super(); this.mix = new VaneMix(sampleRate); this.port.onmessage = e => this.mix.push(e.data); }
              process(_, [out]) { this.mix.render(out[0], out[1] || out[0], currentTime); return true; }
            });`)));
          const node = new AudioWorkletNode(context, 'vane-tab-share-mix', { numberOfInputs: 0, outputChannelCount: [2] });
          node.connect(out);
          share.audio = m => node.port.postMessage(m, [m.data.buffer]);
        } catch (e) {
          const mix = new VaneMix(context.sampleRate);
          const node = context.createScriptProcessor(2048, 1, 2);
          node.onaudioprocess = e => {
            const L = e.outputBuffer.getChannelData(0), R = e.outputBuffer.getChannelData(1);
            L.fill(0); R.fill(0); mix.render(L, R, context.currentTime);
          };
          node.connect(out);
          // A script processor only runs while something pulls it all the way to the speakers.
          const silent = new GainNode(context, { gain: 0 });
          node.connect(silent); silent.connect(context.destination);
          share.audio = m => mix.push(m);
        }
        share.context = context;
        return out.stream.getAudioTracks()[0];
      }

      function end(id, byPage) {
        const share = shares.get(id);
        if (!share) return;
        shares.delete(id);
        if (byPage) post({ op: 'stop', id }).catch(() => {});
        try { share.video && share.video.close(); } catch (e) {}
        try { share.context && share.context.close(); } catch (e) {}
        for (const { track, stop } of share.tracks) {
          if (track.readyState !== 'live') continue;
          stop();
          if (!byPage) track.dispatchEvent(new Event('ended'));
        }
      }

      // What native calls. A random name only to stay out of the page's way: a page that
      // calls these itself can feed its own track, which it could do anyway.
      Object.defineProperty(window, key, { value: Object.freeze({
        // Window and Entire Screen: WebKit's own call, made inside the gesture native's
        // evaluation carries, because the page's click was spent on Vane's picker.
        system(request) {
          const options = asked.get(request);
          if (options === undefined) return false;
          systems.set(request, original.call(navigator.mediaDevices, options));
          return true;
        },
        v(id, data, isKey, timestamp, description, codec, width, height) {
          const share = shares.get(id);
          if (!share || !share.video) return;
          share.width = width; share.height = height;
          if (isKey && description && share.configured !== description) {
            share.configured = description;
            share.video.configure({ codec, description: fromBase64.call(Uint8Array, description), optimizeForLatency: true,
                                    codedWidth: width, codedHeight: height });
          }
          if (!share.configured) { if (isKey) return; post({ op: 'keyframe', id }).catch(() => {}); return; }
          const bytes = fromBase64.call(Uint8Array, data);
          share.video.decode({ type: isKey ? 'key' : 'delta', timestamp, data: bytes.buffer });
        },
        a(id, src, sr, data) {
          const share = shares.get(id);
          if (!share || !share.audio) return;
          const bytes = fromBase64.call(Uint8Array, data);
          share.audio({ src, sr, data: new Int16Array(bytes.buffer, 0, bytes.length >> 1) });
        },
        end(id) { end(id, false); },
      }) });

      async function getDisplayMedia(options) {
        check(options);
        // The isolated world vouches for the click; the page cannot.
        dispatchEvent(new Event('\(gestureEvent)'));
        const activated = navigator.userActivation.isActive;
        // Made now, inside the click: an AudioContext made after the picker answers would be
        // a context with no user activation, which may never start.
        let context = null;
        if (activated && options && options.audio) { try { context = new AudioContext({ sampleRate: 48000 }); } catch (e) {} }
        const request = ++requests;
        asked.set(request, options);
        let reply;
        try { reply = await post({ op: 'request', key, request, options: plain(options) || {} }); }
        catch (e) { reply = { choice: 'cancel' }; }
        asked.delete(request);
        if (!reply || reply.choice !== 'tab') { try { context && context.close(); } catch (e) {} }
        if (!reply || reply.choice === 'cancel') throw denied();
        // No gesture, or a page Vane does not answer for: exactly what WebKit would have done.
        if (reply.choice === 'webkit') return original.call(this, options);
        if (reply.choice === 'system') {
          const pending = systems.get(request);
          systems.delete(request);
          if (!pending) throw denied();
          return pending;
        }
        const share = { id: reply.id, width: reply.width, height: reply.height, fps: reply.fps, tracks: [], configured: null };
        shares.set(share.id, share);
        const tracks = [];
        let video = await workerVideo(share);
        if (!video) video = canvasVideo(share);
        dress(share, video, { displaySurface: 'browser', logicalSurface: true, cursor: 'never' });
        tracks.push(video);
        if (reply.audio && context) {
          try { const audio = await audioTrack(share, context); dress(share, audio, null); tracks.push(audio); } catch (e) {}
        } else { try { context && context.close(); } catch (e) {} }
        if (!shares.has(share.id)) throw new DOMException('The share was stopped.', 'AbortError');
        post({ op: 'ready', id: share.id, audio: tracks.length > 1 }).catch(() => {});
        return new MediaStream(tracks);
      }
      Object.defineProperty(devices, 'getDisplayMedia', { configurable: true, enumerable: true, writable: true,
        value: ({ getDisplayMedia(options) {
          if (!(this instanceof MediaDevices)) return Promise.reject(new TypeError('Illegal invocation'));
          return getDisplayMedia.call(this, options);
        } }).getDisplayMedia });
    })();
    """

    /// Every frame: an embedded player is as much the tab's sound as the page's own.
    ///
    /// Web Audio: every connection a page makes to a context's speakers is also made to a
    /// silent bus, which nothing pulls (so it costs nothing) until a share arms it with a
    /// tap. `destination` itself is left alone — pages read its channel count.
    ///
    /// Media elements: routed through a context of ours with `createMediaElementSource`,
    /// and only while armed, and only where WebKit will hand the graph real samples. That
    /// is a blob or data URL (MSE players such as YouTube) or a CORS-checked load. Anything
    /// else — a plain cross-origin file, a same-origin URL that may redirect elsewhere, DRM
    /// — comes out of the graph as silence, and since routing is permanent the user would
    /// lose the sound too. Those are left untouched and are not in the tab's audio.
    static let tap = """
    (() => {
      const handler = window.webkit && webkit.messageHandlers && webkit.messageHandlers.\(tapName);
      if (!handler || !window.AudioNode || !window.AudioContext) return;
      const post = handler.postMessage.bind(handler);
      const proto = AudioNode.prototype, connect = proto.connect, disconnect = proto.disconnect;
      const Destination = window.AudioDestinationNode, Gain = window.GainNode, Media = window.HTMLMediaElement;
      const play = Media.prototype.play;
      const toBase64 = Uint8Array.prototype.toBase64;
      const token = Array.from(crypto.getRandomValues(new Uint32Array(2)), n => n.toString(16)).join('');
      const buses = new WeakMap(), contexts = [], seen = [], seenSet = new WeakSet(), routed = new WeakSet();
      let armed = false, greeted = false, mediaContext = null, moduleURL = null;
      const tapSource = `registerProcessor('vane-tab-share-tap', class extends AudioWorkletProcessor {
        constructor() { super(); this.l = []; this.r = []; this.n = 0; }
        process([input]) {
          if (input && input.length) {
            this.l.push(input[0].slice()); this.r.push((input[1] || input[0]).slice()); this.n += input[0].length;
            if (this.n >= 960) { this.port.postMessage([this.l, this.r]); this.l = []; this.r = []; this.n = 0; }
          }
          return true;
        }
      });`;

      function greet() {
        if (greeted) return;
        greeted = true;
        post({ op: 'hello', token }).then(reply => { if (reply && reply.armed) arm(true); }, () => {});
      }
      function bus(context) {
        let b = buses.get(context);
        if (!b) {
          b = { gain: new Gain(context), tap: null, loading: false, loaded: false };
          buses.set(context, b);
          contexts.push(new WeakRef(context));
          greet();
          if (armed) tap(context, b);
        }
        return b;
      }
      function send(context, left, right) {
        if (!armed) return;
        const n = left.length, pcm = new Int16Array(n * 2);
        for (let i = 0; i < n; i++) {
          pcm[2 * i] = Math.max(-1, Math.min(1, left[i])) * 32767;
          pcm[2 * i + 1] = Math.max(-1, Math.min(1, right[i])) * 32767;
        }
        post({ op: 'pcm', token, sr: context.sampleRate, data: toBase64.call(new Uint8Array(pcm.buffer)) }).catch(() => {});
      }
      function join(parts) {
        let n = 0; for (const p of parts) n += p.length;
        const out = new Float32Array(n); let o = 0;
        for (const p of parts) { out.set(p, o); o += p.length; }
        return out;
      }
      function tap(context, b) {
        if (b.tap || b.loading || context.state === 'closed') return;
        const attach = node => { connect.call(b.gain, node); b.tap = node; };
        // A page whose CSP refuses blob worklets still gets heard, on the main thread.
        const fallback = () => {
          if (!armed || b.tap) return;
          const node = context.createScriptProcessor(2048, 2, 2);
          node.onaudioprocess = e => send(context, e.inputBuffer.getChannelData(0), e.inputBuffer.getChannelData(1));
          const silent = new Gain(context, { gain: 0 });
          connect.call(node, silent); connect.call(silent, context.destination);
          attach(node);
        };
        const make = () => {
          if (!armed || b.tap) return;
          const node = new AudioWorkletNode(context, 'vane-tab-share-tap',
            { numberOfInputs: 1, numberOfOutputs: 0, channelCount: 2, channelCountMode: 'explicit' });
          node.port.onmessage = e => send(context, join(e.data[0]), join(e.data[1]));
          attach(node);
        };
        if (b.loaded) { make(); return; }
        b.loading = true;
        moduleURL = moduleURL || URL.createObjectURL(new Blob([tapSource], { type: 'text/javascript' }));
        const within = (ms, promise) => Promise.race([promise, new Promise((_, reject) => setTimeout(() => reject(new Error('timeout')), ms))]);
        within(2000, context.audioWorklet.addModule(moduleURL)).then(() => { b.loaded = true; b.loading = false; make(); },
                                                         () => { b.loading = false; fallback(); });
      }
      function untap(b) {
        if (!b.tap) return;
        try { disconnect.call(b.gain, b.tap); } catch (e) {}
        try { b.tap.onaudioprocess = null; b.tap.port && (b.tap.port.onmessage = null); } catch (e) {}
        b.tap = null;
      }

      proto.connect = ({ connect(target, output, input) {
        const result = connect.apply(this, arguments);
        if (target instanceof Destination) { try { connect.call(this, bus(this.context).gain, output || 0); } catch (e) {} }
        return result;
      } }).connect;
      proto.disconnect = ({ disconnect(target, output) {
        const result = disconnect.apply(this, arguments);
        if (target instanceof Destination) {
          const b = buses.get(this.context);
          if (b) { try { arguments.length > 1 ? disconnect.call(this, b.gain, output) : disconnect.call(this, b.gain); } catch (e) {} }
        }
        return result;
      } }).disconnect;

      function eligible(el) {
        if (el.mediaKeys || el.srcObject) return false;
        const src = el.currentSrc || el.src;
        if (!src) return false;
        let url;
        try { url = new URL(src, location.href); } catch (e) { return false; }
        if (url.protocol === 'blob:' || url.protocol === 'data:') return true;
        return el.crossOrigin !== null && el.readyState > 0 && !el.error;
      }
      async function route(el) {
        if (routed.has(el) || !eligible(el)) return;
        if (!mediaContext) { try { mediaContext = new AudioContext(); } catch (e) { return; } }
        // Routing into a context that is not running would silence the element for the user.
        if (mediaContext.state !== 'running') { try { await mediaContext.resume(); } catch (e) {} }
        if (mediaContext.state !== 'running' || routed.has(el) || !armed) return;
        routed.add(el);
        let source;
        try { source = mediaContext.createMediaElementSource(el); } catch (e) { return; }
        connect.call(source, mediaContext.destination);
        connect.call(source, bus(mediaContext).gain);
      }
      function remember(el) {
        if (!(el instanceof Media)) return;
        if (!seenSet.has(el)) { seenSet.add(el); seen.push(new WeakRef(el)); }
        greet();
        if (armed) route(el);
      }
      Media.prototype.play = ({ play() { remember(this); return play.apply(this, arguments); } }).play;
      // 'playing' too: a CORS-checked element is only known to have loaded once it has data.
      document.addEventListener('play', e => remember(e.target), true);
      document.addEventListener('playing', e => remember(e.target), true);

      function arm(on) {
        armed = !!on;
        for (const ref of contexts) {
          const context = ref.deref();
          const b = context && buses.get(context);
          if (!b) continue;
          if (armed) tap(context, b); else untap(b);
        }
        if (armed) for (const ref of seen) { const el = ref.deref(); if (el) route(el); }
      }
      Object.defineProperty(window, '__vaneTabAudio_' + token, { value: arm });
    })();
    """

    static func install(on controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: gesture, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: gestureWorld))
        controller.addUserScript(WKUserScript(source: request, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .page))
        controller.addUserScript(WKUserScript(source: tap, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: .page))
    }
}
