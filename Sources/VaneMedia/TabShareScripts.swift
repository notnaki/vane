import Foundation
import WebKit
import vane

/// The page halves of tab sharing, in one page-world script per frame, because a share has
/// two pages:
///
/// - The request half runs in the page that calls `getDisplayMedia` (Meet), in its main
///   frame and its same-origin frames. It puts up Vane's picker instead of WebKit's and
///   turns what native hands back into real tracks: H.264 chunks into WebCodecs, into a
///   `VideoTrackGenerator` track; PCM into an AudioWorklet, into a
///   `MediaStreamAudioDestinationNode` track. Window and Entire Screen still go to WebKit's
///   own `getDisplayMedia`, so the macOS picker answers those exactly as before.
/// - The tap half runs in every frame of every page, and does nothing but remember its
///   audio graph until the page is the one being shared with audio. Then it copies what the
///   page sends to its speakers into 20 ms PCM chunks for native, and that is the tab's
///   audio: only this page's sound, the way Chrome's tab audio is.
///
/// Native never runs script in a page to feed it: every frame of video, every chunk of
/// sound and every change of state is a reply to a message the page sent (`pull`, `wait`).
/// `evaluateJavaScript` runs as a user gesture, so feeding a page through it ~30 times a
/// second would hand the page — and every frame of the shared one — a live click, enough to
/// open popups. The one native call left is the Window / Entire Screen handoff, which needs
/// exactly that gesture, and it reaches a non-configurable entry point named by a key the
/// page did not choose (`key(for:)`).
///
/// Both halves are the page's own scripts and are trusted with nothing: everything they
/// post is checked again in `TabShareService`, and nothing they post is ever turned into
/// script.
@MainActor enum TabShareScripts {
    static let requestName = "vaneTabShare"
    static let tapName = "vaneTabAudio"
    static let gestureName = "vaneTabShareGesture"
    /// Page code cannot reach this world, so "the user just clicked" is not the page's to claim.
    static let gestureWorld = WKContentWorld.vane

    /// Each web view's own random name for the handoff entry point and the gesture event,
    /// fixed in its scripts' source at configuration time. Native reads it from here, never
    /// from a message.
    private static let keys = NSMapTable<WKUserContentController, NSString>.weakToStrongObjects()

    static func key(for controller: WKUserContentController) -> String? { keys.object(forKey: controller) as String? }

    static func install(on controller: WKUserContentController) {
        let key = "_" + String(format: "%016llx", UInt64.random(in: .min ... .max))
        keys.setObject(key as NSString, forKey: controller)
        controller.addUserScript(WKUserScript(source: gesture(key), injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: gestureWorld))
        controller.addUserScript(WKUserScript(source: page(key), injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: .page))
    }

    static func gesture(_ key: String) -> String {
        #"""
        addEventListener('\#(key)', e => {
          if (navigator.userActivation.isActive) webkit.messageHandlers.\#(gestureName).postMessage(1);
        }, true);
        """#
    }

    /// The receiving page's mixer, one ring per sending audio graph, resampled to the
    /// track's rate. Written once and used two ways: as an AudioWorklet processor, and on
    /// the main thread under a ScriptProcessor when the page's CSP refuses a blob worklet.
    /// Drift between the sender's clock and ours is absorbed by dropping back to 80 ms
    /// whenever a ring gets more than 250 ms ahead. At most 16 rings, each half a second
    /// of its sender's rate (a ring goes 5 s after its last chunk): what a page sends can
    /// never make the asking page allocate without bound.
    static let mixer = #"""
    function VaneMix(rate) { this.rings = new Map(); this.rate = rate; this.now = 0; }
    VaneMix.prototype.push = function (m) {
      let s = this.rings.get(m.src);
      if (!s || s.l.length < m.sr / 2) {
        if (!s && this.rings.size >= 16) return;
        let size = 8192; while (size < m.sr / 2) size *= 2;
        s = { l: new Float32Array(size), r: new Float32Array(size), mask: size - 1, w: 0, rd: 0, live: false };
        this.rings.set(m.src, s);
      }
      s.step = m.sr / this.rate; s.at = this.now;
      const d = m.data, n = d.length >> 1, k = s.mask;
      for (let i = 0; i < n; i++) { s.l[(s.w + i) & k] = d[2 * i] / 32768; s.r[(s.w + i) & k] = d[2 * i + 1] / 32768; }
      s.w += n;
      if (s.w - s.rd > m.sr * 0.25) s.rd = s.w - m.sr * 0.08;
      if (!s.live && s.w - s.rd >= m.sr * 0.04) s.live = true;
    };
    VaneMix.prototype.render = function (L, R, now) {
      this.now = now;
      for (const [key, s] of this.rings) {
        if (now - s.at > 5) { this.rings.delete(key); continue; }
        if (!s.live) continue;
        const k = s.mask;
        for (let i = 0; i < L.length; i++) {
          if (s.w - s.rd < 2) { s.live = false; break; }
          const p = Math.floor(s.rd), f = s.rd - p, a = p & k, b = (p + 1) & k;
          L[i] += s.l[a] + (s.l[b] - s.l[a]) * f;
          R[i] += s.r[a] + (s.r[b] - s.r[a]) * f;
          s.rd += s.step;
        }
      }
    };
    """#

    /// Video: WebCodecs into a VideoTrackGenerator, which WebKit has only in a worker; the
    /// worker hands the track over. It answers `drain` once its decoder and the track have
    /// caught up, and the page pulls no more until then: that is the backpressure.
    private static let worker = #"""
    let decoder = null, writer = null, writing = 0, waiting = 0;
    const settle = () => {
      if (waiting && (!decoder || decoder.state !== 'configured' || decoder.decodeQueueSize <= 1) && writing <= 1) {
        const w = waiting; waiting = 0; postMessage({ drained: w });
      }
    };
    onmessage = ({ data: m }) => {
      if (m.start) {
        if (typeof VideoTrackGenerator !== 'function') { postMessage({ unsupported: 1 }); return; }
        const generator = new VideoTrackGenerator();
        writer = generator.writable.getWriter();
        postMessage({ track: generator.track }, [generator.track]);
      } else if (m.config) {
        if (!decoder || decoder.state === 'closed') {
          decoder = new VideoDecoder({
            output: f => {
              writing++;
              writer.write(f).then(() => { writing--; settle(); }, () => { writing--; f.close(); postMessage({ gone: 1 }); });
            },
            error: () => postMessage({ broken: 1 }),
          });
          decoder.ondequeue = settle;
        }
        decoder.configure(m.config);
      } else if (m.chunk) {
        if (decoder && decoder.state === 'configured') decoder.decode(new EncodedVideoChunk(m.chunk));
      } else if (m.drain) {
        waiting = m.drain; settle();
      } else if (m.end) {
        try { decoder && decoder.state !== 'closed' && decoder.close(); } catch (e) {}
        try { writer && writer.close(); } catch (e) {}
        close();
      }
    };
    """#

    // swiftlint:disable function_body_length
    static func page(_ key: String) -> String {
        #"""
        (() => {
          const handlers = window.webkit && webkit.messageHandlers;
          const requestHandler = handlers && handlers.\#(requestName), tapHandler = handlers && handlers.\#(tapName);
          if (!requestHandler && !tapHandler) return;

          // Builtins as they were before any page script ran.
          const apply = Reflect.apply, construct = Reflect.construct, defineProperty = Object.defineProperty,
                create = Object.create, ownKeys = Object.keys, isArray = Array.isArray, freeze = Object.freeze;
          const wmGet = WeakMap.prototype.get, nativeToString = Function.prototype.toString;
          const later = setTimeout, EventC = Event, dispatch = EventTarget.prototype.dispatchEvent;
          const listen = EventTarget.prototype.addEventListener;

          // What Vane puts in place of a built-in reads as one: same name and length, and
          // `toString` says native code.
          const disguised = new WeakMap();
          function disguise(fn, name, length) {
            defineProperty(fn, 'name', { value: name });
            defineProperty(fn, 'length', { value: length });
            disguised.set(fn, 'function ' + name + '() {\n    [native code]\n}');
            return fn;
          }
          defineProperty(Function.prototype, 'toString', { writable: true, configurable: true, enumerable: false,
            value: disguise(({ toString() {
              const s = apply(wmGet, disguised, [this]);
              return s !== undefined ? s : apply(nativeToString, this, arguments);
            } }).toString, 'toString', 0) });
          function replace(owner, name, length, fn) {
            const old = Object.getOwnPropertyDescriptor(owner, name);
            defineProperty(owner, name, { value: disguise(fn, name, length), writable: true, configurable: true,
                                          enumerable: old ? old.enumerable : true });
          }
          function within(ms, promise, fallback) {
            return Promise.race([promise, new Promise(resolve => later(() => resolve(fallback), ms))]);
          }

          let sameOrigin = false;
          try { sameOrigin = window === top || top.location.origin === location.origin; } catch (e) {}
          if (requestHandler && isSecureContext && sameOrigin && window.MediaDevices
              && typeof MediaDevices.prototype.getDisplayMedia === 'function') request();
          if (tapHandler && window.AudioNode && window.AudioContext) tap();

          // MARK: - The asking page

          function request() {
            const post = requestHandler.postMessage.bind(requestHandler);
            const devices = MediaDevices.prototype, original = devices.getDisplayMedia;
            const mediaDevices = navigator.mediaDevices;
            const fromBase64 = Uint8Array.fromBase64;
            const shares = new Map();
            // Read under native's gesture by `system`, so only plain, prototype-less objects.
            const pending = create(null), systems = create(null);
            let requests = 0;
            \#(mixer)
            const denied = () => new DOMException('Permission denied', 'NotAllowedError');
            const blob = source => URL.createObjectURL(new Blob([source], { type: 'text/javascript' }));

            // Window and Entire Screen: WebKit's own call, made inside the gesture native's
            // call carries, because the page's click was spent on Vane's picker. Only
            // builtins taken above and objects with no prototype, so no page code runs
            // inside that gesture.
            defineProperty(window, '\#(key)', { value: freeze({ system(r) {
              const options = pending[r];
              if (options === undefined) return false;
              pending[r] = undefined;
              systems[r] = apply(original, mediaDevices, [options]);
              return true;
            } }) });

            // The page's options, copied while the page's own call is running: plain JSON for
            // native, and prototype-less objects for WebKit's call, whose reading them must
            // find nothing the page hung on Object.prototype.
            function bare(value, depth) {
              if (value === null || typeof value !== 'object') {
                return typeof value === 'function' || typeof value === 'symbol' || typeof value === 'bigint' ? undefined : value;
              }
              if (depth > 4) return undefined;
              if (isArray(value)) return value.length && typeof value[0] === 'string' ? value[0] : undefined;
              if (value instanceof CaptureControllerType) return undefined;
              const out = create(null);
              for (const k of ownKeys(value)) { const v = bare(value[k], depth + 1); if (v !== undefined) out[k] = v; }
              return out;
            }
            const json = value => { try { return value == null ? {} : JSON.parse(JSON.stringify(bare(value, 0))); } catch (e) { return {}; } };

            // Chrome's rules for the call itself, before anything is shown.
            const fail = message => new TypeError("Failed to execute 'getDisplayMedia' on 'MediaDevices': " + message);
            function check(options) {
              if (options === undefined || options === null) return;
              if (typeof options !== 'object') throw fail('The provided value is not of type \'DisplayMediaStreamOptions\'.');
              if (options.video === false) throw fail('video must be requested');
              if (options.preferCurrentTab === true && options.selfBrowserSurface === 'exclude')
                throw fail('Self-contradictory configuration (preferCurrentTab and selfBrowserSurface=exclude).');
              for (const kind of ['video', 'audio']) {
                const c = options[kind];
                if (!c || typeof c !== 'object') continue;
                if ('advanced' in c) throw fail('Advanced constraints are not supported');
                for (const name in c) {
                  const v = c[name];
                  if (v && typeof v === 'object' && ('min' in v || 'exact' in v)) throw fail('min and exact constraints are not supported');
                }
              }
            }

            // CaptureController, as Chrome has it: where the user's eyes go once a tab is
            // shared. Chrome brings the shared tab forward unless the page says otherwise,
            // before the promise resolves or in the same task as it does.
            const behaviors = ['focus-captured-surface', 'focus-capturing-application', 'no-focus-change'];
            const controllers = new WeakMap();
            let CaptureControllerType = window.CaptureController;
            const controlOf = c => {
              if (!(c instanceof CaptureControllerType)) return null;
              let state = controllers.get(c);
              if (!state) controllers.set(c, state = { behavior: null, used: false, decided: false, ended: false });
              return state;
            };
            if (typeof CaptureControllerType === 'function' && CaptureControllerType.prototype.setFocusBehavior) {
              const set = CaptureControllerType.prototype.setFocusBehavior;
              replace(CaptureControllerType.prototype, 'setFocusBehavior', 1, function setFocusBehavior(b) {
                const result = apply(set, this, arguments);
                const state = controlOf(this);
                if (state) state.behavior = String(b);
                return result;
              });
            } else {
              const Controller = disguise(function CaptureController() {
                if (new.target === undefined) throw new TypeError("Constructor requires 'new'");
                return construct(EventTarget, [], new.target);
              }, 'CaptureController', 0);
              Object.setPrototypeOf(Controller, EventTarget);
              Controller.prototype = create(EventTarget.prototype);
              defineProperty(Controller, 'prototype', { writable: false });
              defineProperty(Controller.prototype, 'constructor', { value: Controller, writable: true, configurable: true });
              defineProperty(Controller.prototype, Symbol.toStringTag, { value: 'CaptureController', configurable: true });
              CaptureControllerType = Controller;
              replace(Controller.prototype, 'setFocusBehavior', 1, function setFocusBehavior(b) {
                const state = controlOf(this);
                if (!state) throw new TypeError('Can only call CaptureController.setFocusBehavior on instances of CaptureController');
                b = String(b);
                if (!behaviors.includes(b)) throw new TypeError("Argument 1 ('focusBehavior') to CaptureController.setFocusBehavior must be one of: " + behaviors.map(v => '"' + v + '"').join(', '));
                if (state.decided || state.ended) throw new DOMException('The focus decision has already been made.', 'InvalidStateError');
                state.behavior = b;
              });
              defineProperty(window, 'CaptureController', { value: Controller, writable: true, configurable: true, enumerable: false });
            }

            // The tracks look like Chrome's: a tab is a 'browser' surface, and the user's Stop
            // ends them with an 'ended' event, which `stop()` by itself never fires. Patched on
            // the prototype, once a tab is first shared, so a track carries no own properties.
            const dressed = new WeakMap();
            let native = null;
            function dressTracks() {
              if (native) return;
              const T = MediaStreamTrack.prototype;
              native = { getSettings: T.getSettings, getCapabilities: T.getCapabilities, stop: T.stop, clone: T.clone,
                         label: Object.getOwnPropertyDescriptor(T, 'label').get };
              replace(T, 'getSettings', 0, function getSettings() {
                const s = apply(native.getSettings, this, arguments), d = dressed.get(this);
                if (d && d.video) {
                  s.displaySurface = 'browser'; s.logicalSurface = true; s.cursor = 'never';
                  s.width = d.share.width; s.height = d.share.height; s.frameRate = d.share.fps;
                }
                if (d && !d.video) s.suppressLocalAudioPlayback = d.share.suppress;
                return s;
              });
              replace(T, 'getCapabilities', 0, function getCapabilities() {
                const c = apply(native.getCapabilities, this, arguments), d = dressed.get(this);
                if (d && d.video) c.displaySurface = 'browser';
                return c;
              });
              // Track by track, as Chrome has it: the share ends when every track and every
              // clone has stopped; the picture alone stops once its tracks all have.
              replace(T, 'stop', 0, function stop() {
                const d = dressed.get(this), live = d && this.readyState === 'live';
                const result = apply(native.stop, this, arguments);
                if (live && d.video && d.share.tracks.every(t => !dressed.get(t).video || t.readyState !== 'live')) videoDone(d.share);
                if (live) settle(d.share);
                return result;
              });
              replace(T, 'clone', 0, function clone() {
                const copy = apply(native.clone, this, arguments), d = dressed.get(this);
                if (d && shares.get(d.share.id) === d.share) dress(d.share, copy, d.video);
                return copy;
              });
              const label = disguise(({ get label() { const d = dressed.get(this);
                return d ? 'web-contents-media-stream://' + d.share.id : apply(native.label, this, arguments); } }).__lookupGetter__('label'), 'get label', 0);
              defineProperty(T, 'label', { get: label, set: undefined, enumerable: true, configurable: true });
            }
            function dress(share, track, video) {
              dressed.set(track, { share, video });
              share.tracks.push(track);
            }
            function settle(share) {
              if (shares.get(share.id) === share && share.tracks.every(t => t.readyState !== 'live')) end(share.id, true, false);
            }
            function videoDone(share) {
              share.videoGone = true;
              settle(share);
            }

            function workerVideo(share) {
              return new Promise(resolve => {
                let worker;
                try { worker = new Worker(blob(`\#(worker)`)); } catch (e) { resolve(null); return; }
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
                    let drains = 0;
                    const waits = new Map();
                    worker.onmessage = ({ data }) => {
                      if (data.broken) share.configured = null;
                      // The generator's track and its clones were all stopped: the picture
                      // stops, the sound goes on (see the `stop` patch).
                      else if (data.gone) videoDone(share);
                      else if (data.drained && waits.has(data.drained)) { waits.get(data.drained)(); waits.delete(data.drained); }
                    };
                    share.video = {
                      configure: config => worker.postMessage({ config }),
                      decode: chunk => worker.postMessage({ chunk }, [chunk.data]),
                      drained: () => within(1000, new Promise(r => { const n = ++drains; waits.set(n, r); worker.postMessage({ drain: n }); })),
                      close: () => worker.postMessage({ end: 1 }),
                    };
                    resolve(data.track);
                  } else if (data.unsupported) give();
                };
                worker.postMessage({ start: 1 });
              });
            }

            // A page whose CSP refuses blob workers gets the decoder on the main thread,
            // drawing into a canvas stream.
            function canvasVideo(share) {
              const canvas = document.createElement('canvas');
              canvas.width = share.width; canvas.height = share.height;
              const context = canvas.getContext('2d');
              let decoder = null;
              share.video = {
                configure: config => {
                  if (!decoder || decoder.state === 'closed') decoder = new VideoDecoder({
                    output: frame => { context.drawImage(frame, 0, 0, canvas.width, canvas.height); frame.close(); },
                    error: () => { share.configured = null; },
                  });
                  decoder.configure(config);
                },
                decode: chunk => { if (decoder && decoder.state === 'configured') decoder.decode(new EncodedVideoChunk(chunk)); },
                drained: () => within(1000, new Promise(r => {
                  const check = () => { if (!decoder || decoder.state !== 'configured' || decoder.decodeQueueSize <= 1) r(); else decoder.addEventListener('dequeue', check, { once: true }); };
                  check();
                })),
                close: () => { try { decoder && decoder.state !== 'closed' && decoder.close(); } catch (e) {} },
              };
              return canvas.captureStream(share.fps).getVideoTracks()[0];
            }

            // Audio: the mixer above, as a worklet if the CSP lets one load, else on the main thread.
            async function audioTrack(share, context) {
              // A context that will not start must not hold the page's promise forever.
              if (context.state !== 'running') await within(1000, context.resume().catch(() => {}));
              const out = new MediaStreamAudioDestinationNode(context, { channelCount: 2 });
              try {
                await within(2000, context.audioWorklet.addModule(blob(`${VaneMix.toString()}
                  VaneMix.prototype.push = ${VaneMix.prototype.push.toString()};
                  VaneMix.prototype.render = ${VaneMix.prototype.render.toString()};
                  registerProcessor('vane-tab-share-mix', class extends AudioWorkletProcessor {
                    constructor() { super(); this.mix = new VaneMix(sampleRate); this.port.onmessage = e => this.mix.push(e.data); }
                    process(_, [out]) { this.mix.render(out[0], out[1] || out[0], currentTime); return true; }
                  });`)), Promise.reject(new Error('timeout')));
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

            // Native answers a pull when it has something, or after a second with nothing.
            async function pumpVideo(share) {
              while (shares.get(share.id) === share && !share.videoGone) {
                let reply = null;
                try { reply = await post({ op: 'pull', id: share.id, kind: 'video' }); } catch (e) {}
                if (shares.get(share.id) !== share || share.videoGone) return;
                if (!reply || reply.ended) { end(share.id, false, true); return; }
                const chunks = isArray(reply.chunks) ? reply.chunks : [];
                for (const c of chunks) { try { feed(share, c); } catch (e) {} }
                if (chunks.length) await share.video.drained();
              }
            }
            function feed(share, c) {
              if (c.x && share.configured !== c.x) {
                share.configured = c.x;
                share.video.configure({ codec: c.c, description: fromBase64.call(Uint8Array, c.x), optimizeForLatency: true,
                                        codedWidth: c.w, codedHeight: c.h });
              }
              if (!share.configured) { if (!c.k) post({ op: 'keyframe', id: share.id }).catch(() => {}); return; }
              share.video.decode({ type: c.k ? 'key' : 'delta', timestamp: c.t, data: fromBase64.call(Uint8Array, c.d).buffer });
            }
            async function pumpAudio(share) {
              while (shares.get(share.id) === share) {
                let reply = null;
                try { reply = await post({ op: 'pull', id: share.id, kind: 'audio' }); } catch (e) {}
                if (shares.get(share.id) !== share) return;
                if (!reply || reply.ended) { end(share.id, false, true); return; }
                // A context the click made can still start late on a busy Mac, or need the
                // page's next click: keep asking, so the track is heard once it may run.
                if (share.context.state === 'suspended') share.context.resume().catch(() => {});
                for (const c of isArray(reply.chunks) ? reply.chunks : []) {
                  try {
                    const bytes = fromBase64.call(Uint8Array, c.d);
                    share.audio({ src: c.s, sr: c.r, data: new Int16Array(bytes.buffer, 0, bytes.length >> 1) });
                  } catch (e) {}
                }
              }
            }

            function end(id, tellNative, fireEnded) {
              const share = shares.get(id);
              if (!share) return;
              shares.delete(id);
              if (share.controller) share.controller.ended = true;
              if (tellNative) post({ op: 'stop', id }).catch(() => {});
              try { share.video && share.video.close(); } catch (e) {}
              try { share.context && share.context.close(); } catch (e) {}
              for (const track of share.tracks) {
                if (track.readyState !== 'live') continue;
                apply(native.stop, track, []);
                if (fireEnded) track.dispatchEvent(new Event('ended'));
              }
            }
            // A page put in the back/forward cache would come back holding a live track with
            // no frames behind it. Chrome keeps such a page out of the cache; here it ends.
            apply(listen, window, ['pagehide', () => { for (const id of Array.from(shares.keys())) end(id, true, true); }]);

            async function getDisplayMedia(self, options) {
              check(options);
              const controller = options && options.controller;
              const control = controller !== undefined && controller !== null ? controlOf(controller) : null;
              if (controller !== undefined && controller !== null && !control)
                throw fail("Failed to read the 'controller' property from 'DisplayMediaStreamOptions': Failed to convert value to 'CaptureController'.");
              if (control) {
                if (control.used) throw new DOMException('A CaptureController can only be used once.', 'InvalidStateError');
                control.used = true;
              }
              // The isolated world vouches for the click; the page cannot.
              apply(dispatch, window, [new EventC('\#(key)')]);
              const activated = navigator.userActivation.isActive;
              // Made now, inside the click: an AudioContext made after the picker answers would
              // be a context with no user activation, which may never start.
              let context = null;
              if (activated && options && options.audio) { try { context = new AudioContext({ sampleRate: 48000 }); } catch (e) {} }
              const r = ++requests;
              pending[r] = bare(options, 0) || create(null);
              let reply = null;
              try { reply = await post({ op: 'request', request: r, options: json(options) }); } catch (e) {}
              pending[r] = undefined;
              if (!reply || reply.choice !== 'tab') { try { context && context.close(); } catch (e) {} }
              if (!reply || reply.choice === 'cancel') throw denied();
              // No gesture, or a page Vane does not answer for: exactly what WebKit would have done.
              if (reply.choice === 'webkit') return apply(original, self, [options]);
              if (reply.choice === 'system') {
                const made = systems[r];
                systems[r] = undefined;
                if (!made) throw denied();
                return made;
              }
              dressTracks();
              const share = { id: String(reply.id), width: reply.width, height: reply.height, fps: reply.fps,
                              suppress: !!reply.suppress, tracks: [], configured: null, controller: control };
              shares.set(share.id, share);
              const tracks = [];
              let video = await workerVideo(share);
              if (!video) video = canvasVideo(share);
              dress(share, video, true);
              tracks.push(video);
              if (reply.audio && context) {
                try { share.context = context; const audio = await audioTrack(share, context); dress(share, audio, false); tracks.push(audio); } catch (e) {}
              } else { try { context && context.close(); } catch (e) {} }
              let ready = false;
              if (shares.get(share.id) === share) { try { ready = await post({ op: 'ready', id: share.id, audio: tracks.length > 1 }); } catch (e) {} }
              if (ready !== true) { end(share.id, false, false); throw new DOMException('The share was stopped.', 'AbortError'); }
              pumpVideo(share);
              if (tracks.length > 1) pumpAudio(share);
              // Chrome's focus decision: after the promise resolves and the page's own reaction
              // to it, in a later task.
              later(() => {
                if (control) control.decided = true;
                const b = control && control.behavior;
                post({ op: 'focus', id: share.id, focus: !b || b === 'focus-captured-surface' }).catch(() => {});
              }, 0);
              return new MediaStream(tracks);
            }
            replace(devices, 'getDisplayMedia', 0, ({ getDisplayMedia(options) {
              if (!(this instanceof MediaDevices)) return Promise.reject(new TypeError('Can only call MediaDevices.getDisplayMedia on instances of MediaDevices'));
              return getDisplayMedia(this, options);
            } }).getDisplayMedia);
          }

          // MARK: - Every page: its own sound

          function tap() {
            const post = tapHandler.postMessage.bind(tapHandler);
            const proto = AudioNode.prototype, nativeConnect = proto.connect, nativeDisconnect = proto.disconnect;
            const RealContext = AudioContext, Destination = AudioDestinationNode, Gain = GainNode, Media = HTMLMediaElement;
            const StreamOut = window.MediaStreamAudioDestinationNode, StreamIn = window.MediaStreamAudioSourceNode;
            const nativePlay = Media.prototype.play, WR = window.WeakRef;
            const toBase64 = Uint8Array.prototype.toBase64, entriesByName = Performance.prototype.getEntriesByName;
            const token = Array.from(crypto.getRandomValues(new Uint32Array(2)), n => n.toString(16).padStart(8, '0')).join('');
            // Real AudioContexts only: an OfflineAudioContext renders to a buffer, never the speakers.
            const buses = new WeakMap(), contexts = [], seen = [], seenSet = new WeakSet();
            const routes = new WeakMap(), routed = [], pageOwned = new WeakSet(), drm = new WeakSet(), retrying = new WeakSet();
            // The mixer on the far end keeps eight graphs per frame apart; a graph holds one of
            // these numbers only while it is tapped.
            const slots = [];
            let armed = false, quiet = false, greeted = false, backoff = 0, drmFrame = false, mediaContext = null, moduleURL = null;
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

            // Weak lists, swept as they grow.
            function keep(list, value) {
              list.push(new WR(value));
              if (list.length >= (list.mark || 64)) {
                let j = 0;
                for (const ref of list) if (ref.deref()) list[j++] = ref;
                list.length = j; list.mark = Math.max(64, j * 2);
              }
            }

            // Native tells this frame when to tap by answering a waiting message, never by
            // running script in it. A frame native has let go of — its page put in the
            // back/forward cache, or the oldest past a page's 64 — says hello again, later
            // each time, while it still has something to be heard.
            async function greet() {
              if (greeted) return;
              greeted = true;
              let hello = false;
              try { hello = await post({ op: 'hello', token }) === true; } catch (e) {}
              while (hello) {
                let reply = null;
                try { reply = await post({ op: 'wait', token, on: armed, quiet }); } catch (e) {}
                if (!reply) break;
                backoff = 0;
                arm(!!reply.on, !!reply.quiet);
              }
              arm(false, false);
              greeted = false;
              backoff = Math.min(60000, (backoff || 500) * 2);
              later(() => { if (!greeted && (contexts.length || seen.length)) greet(); }, backoff);
            }
            apply(listen, window, ['pageshow', e => {
              if (e.persisted && !greeted && (contexts.length || seen.length)) { backoff = 0; greet(); }
            }]);
            function bus(context) {
              if (!(context instanceof RealContext)) return null;
              let b = buses.get(context);
              if (!b) {
                // Links are weak: a node the page lets go of (a fire-and-forget buffer source)
                // is collected as it would be without Vane, bus connection and all.
                b = { gain: new Gain(context), out: context.destination, links: new WeakMap(), nodes: [], listed: new WeakSet(),
                      tap: null, loading: false, loaded: false, n: -1 };
                buses.set(context, b);
                keep(contexts, context);
                greet();
                if (armed) tapInto(context, b);
              }
              return b;
            }
            function link(b, node, output) {
              let outs = b.links.get(node);
              if (!outs) {
                b.links.set(node, outs = new Set());
                if (!b.listed.has(node)) { b.listed.add(node); keep(b.nodes, node); }
              }
              outs.add(output);
            }
            function slot(context, b) {
              for (let i = 0; i < 8; i++) {
                const other = slots[i] && slots[i].deref(), o = other && buses.get(other);
                if (!o || o === b || (!o.tap && !o.loading) || other.state === 'closed') { slots[i] = new WR(context); return i; }
              }
              return -1;
            }
            function send(context, left, right) {
              const b = buses.get(context);
              if (!armed || !b || b.n < 0) return;
              const n = left.length, pcm = new Int16Array(n * 2);
              for (let i = 0; i < n; i++) {
                pcm[2 * i] = Math.max(-1, Math.min(1, left[i])) * 32767;
                pcm[2 * i + 1] = Math.max(-1, Math.min(1, right[i])) * 32767;
              }
              post({ op: 'pcm', token, ctx: b.n, sr: context.sampleRate, data: toBase64.call(new Uint8Array(pcm.buffer)) }).catch(() => {});
            }
            function join(parts) {
              let n = 0; for (const p of parts) n += p.length;
              const out = new Float32Array(n); let o = 0;
              for (const p of parts) { out.set(p, o); o += p.length; }
              return out;
            }
            function tapInto(context, b) {
              if (b.tap || b.loading || context.state === 'closed') return;
              // A ninth graph tapped at once in one frame is not heard: the far end keeps eight apart.
              if ((b.n = slot(context, b)) < 0) return;
              const attach = node => { apply(nativeConnect, b.gain, [node]); b.tap = node; };
              // A page whose CSP refuses blob worklets still gets heard, on the main thread.
              const fallback = () => {
                if (!armed || b.tap) return;
                const node = context.createScriptProcessor(2048, 2, 2);
                node.onaudioprocess = e => send(context, e.inputBuffer.getChannelData(0), e.inputBuffer.getChannelData(1));
                const silent = new Gain(context, { gain: 0 });
                apply(nativeConnect, node, [silent]); apply(nativeConnect, silent, [b.out]);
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
              within(2000, context.audioWorklet.addModule(moduleURL), Promise.reject(new Error('timeout')))
                .then(() => { b.loaded = true; b.loading = false; make(); }, () => { b.loading = false; fallback(); });
            }
            function untap(b) {
              if (!b.tap) return;
              try { apply(nativeDisconnect, b.gain, [b.tap]); } catch (e) {}
              try { b.tap.onaudioprocess = null; b.tap.port && (b.tap.port.onmessage = null); } catch (e) {}
              b.tap = null;
            }
            // suppressLocalAudioPlayback: the page's sound goes only to the share.
            function silence(on) {
              quiet = on;
              for (const ref of contexts) {
                const context = ref.deref(), b = context && buses.get(context);
                if (!b) continue;
                for (const nodeRef of b.nodes) {
                  const node = nodeRef.deref(), outs = node && b.links.get(node);
                  if (!outs) continue;
                  for (const o of outs) { try { apply(on ? nativeDisconnect : nativeConnect, node, [b.out, o]); } catch (e) {} }
                }
              }
            }

            // Every connection a page makes to a context's speakers is also made to a bus,
            // which nothing pulls (so it costs nothing) until a share arms it with a tap.
            // `destination` itself is left alone — pages read its channel count.
            replace(proto, 'connect', 1, function connect(target) {
              if (!(target instanceof Destination)) return apply(nativeConnect, this, arguments);
              let b = null;
              try { b = bus(target.context); } catch (e) {}
              if (!b) return apply(nativeConnect, this, arguments);
              const output = arguments.length > 1 ? arguments[1] : 0;
              if (!quiet) apply(nativeConnect, this, arguments);
              try { apply(nativeConnect, this, [b.gain, output]); } catch (e) { if (quiet) throw e; return target; }
              link(b, this, output);
              return target;
            });
            replace(proto, 'disconnect', 0, function disconnect() {
              let b = null;
              try { b = buses.get(this.context) || null; } catch (e) {}
              const outs = b && b.links.get(this);
              if (!outs) return apply(nativeDisconnect, this, arguments);
              const target = arguments[0];
              if (arguments.length === 0 || typeof target === 'number') {
                const result = apply(nativeDisconnect, this, arguments);
                if (arguments.length === 0) b.links.delete(this);
                else { outs.delete(target); if (!outs.size) b.links.delete(this); }
                return result;
              }
              if (target !== b.out) return apply(nativeDisconnect, this, arguments);
              const output = arguments.length > 1 ? arguments[1] : undefined;
              if (!quiet) apply(nativeDisconnect, this, arguments);
              else if (output === undefined ? !outs.size : !outs.has(output))
                throw new DOMException('The given destination is not connected.', 'InvalidAccessError');
              for (const o of output === undefined ? Array.from(outs) : [output]) {
                try { apply(nativeDisconnect, this, [b.gain, o]); } catch (e) {}
                outs.delete(o);
              }
              if (!outs.size) b.links.delete(this);
            });

            // Media elements: routed through a context of ours with createMediaElementSource,
            // only while armed, and only where WebKit hands the graph real samples — otherwise
            // routing would silence the element for the user too, for good.
            const nativeKeys = Media.prototype.setMediaKeys, nativeWebkitKeys = Media.prototype.webkitSetMediaKeys;
            if (nativeKeys) replace(Media.prototype, 'setMediaKeys', 1, function setMediaKeys(keys) {
              if (keys && this instanceof Media) drm.add(this);
              return apply(nativeKeys, this, arguments);
            });
            if (nativeWebkitKeys) replace(Media.prototype, 'webkitSetMediaKeys', 1, function webkitSetMediaKeys(keys) {
              if (keys && this instanceof Media) drm.add(this);
              return apply(nativeWebkitKeys, this, arguments);
            });
            const Access = window.MediaKeySystemAccess && MediaKeySystemAccess.prototype;
            const nativeCreateKeys = Access && Access.createMediaKeys;
            if (nativeCreateKeys) replace(Access, 'createMediaKeys', 0, function createMediaKeys() {
              drmFrame = true;
              return apply(nativeCreateKeys, this, arguments);
            });
            for (const type of ['encrypted', 'webkitneedkey'])
              apply(listen, document, [type, e => { if (e.target instanceof Media) drm.add(e.target); }, true]);

            // Blob URLs this frame made from a Blob: the only blob: media WebKit hands a graph
            // samples for. One made for a MediaSource or ManagedMediaSource (YouTube, every
            // MSE player) plays to the speakers but gives a graph silence — measured — so
            // routing it would silence it for the user too. A blob URL from anywhere else (a
            // worker, another frame) is left alone. Kept after a revoke: pages revoke as soon
            // as the element has the URL. The newest 4096.
            const fromBlob = new Map(), BlobType = Blob, nativeObjectURL = URL.createObjectURL;
            replace(URL, 'createObjectURL', 1, function createObjectURL(object) {
              const url = apply(nativeObjectURL, this, arguments);
              if (object instanceof BlobType) {
                fromBlob.set(url, true);
                if (fromBlob.size > 4096) fromBlob.delete(fromBlob.keys().next().value);
              }
              return url;
            });

            const hls = /\.m3u8?$/i, hlsType = /mpegurl/i;
            function clear(el) {
              if (drmFrame || drm.has(el) || pageOwned.has(el) || el.srcObject) return false;
              try { if (el.mediaKeys || el.webkitKeys) return false; } catch (e) {}
              const src = el.currentSrc || el.src;
              if (!src) return false;
              let url;
              try { url = new URL(src, location.href); } catch (e) { return false; }
              if (hls.test(url.pathname) || hlsType.test(el.getAttribute('type') || '')) return false;
              for (const s of el.querySelectorAll('source')) {
                if (hlsType.test(s.type || '') && s.src === el.currentSrc) return false;
              }
              return url;
            }
            // A same-origin file is in the graph only if it did not redirect to another
            // origin, which WebKit would treat as cross-origin and hand the graph silence for.
            // The element's own load says so, with no request of ours: its Resource Timing
            // entries carry their timings only when every hop was same-origin (or allowed by
            // Timing-Allow-Origin). Undecided (undefined) until it has data; false on doubt.
            function sameOriginFile(el, url) {
              if (el.readyState < 2 || el.error) return undefined;
              let entries = [];
              try { entries = apply(entriesByName, performance, [url.href]); } catch (e) {}
              const loads = entries.filter(e => e.initiatorType === 'audio' || e.initiatorType === 'video');
              if (!loads.length) return false;
              return loads.every(e => e.requestStart > 0 && e.responseStart > 0);
            }
            // Whether WebKit hands the graph this element's samples: true, false, or (for a
            // same-origin file still loading) not yet.
            function allowed(el) {
              const url = clear(el);
              if (!url) return false;
              if (url.protocol === 'data:') return true;
              if (url.protocol === 'blob:') return fromBlob.has(el.currentSrc || el.src);
              if (el.crossOrigin !== null && el.readyState > 0 && !el.error) return true;
              if ((url.protocol === 'https:' || url.protocol === 'http:') && location.origin !== 'null' && url.origin === location.origin)
                return sameOriginFile(el, url);
              return false;
            }
            const MES = window.MediaElementAudioSourceNode;
            let nativeSource = null;
            for (let p = RealContext.prototype; p && !nativeSource; p = Object.getPrototypeOf(p))
              if (Object.prototype.hasOwnProperty.call(p, 'createMediaElementSource')) nativeSource = { owner: p, fn: p.createMediaElementSource };
            // Ours is made only once an element is to be routed, and in the same turn, so a
            // play() inside a click makes it in that click: one made later may not be let start.
            function context() {
              if (!mediaContext) { try { mediaContext = new RealContext(); } catch (e) { return null; } }
              return mediaContext;
            }
            async function route(el) {
              if (routes.has(el) || !armed || !nativeSource) return;
              const verdict = allowed(el);
              if (verdict === undefined) { retry(el); return; }
              if (verdict !== true || !context()) return;
              // Routing into a context that is not running would silence the element for the
              // user. One that will not start yet (no click, a busy Mac) is tried again when
              // it changes state or the element plays on, never given up on.
              if (mediaContext.state !== 'running') await within(1000, mediaContext.resume().catch(() => {}));
              if (routes.has(el) || !armed || allowed(el) !== true) return;
              if (mediaContext.state !== 'running') { retry(el); idle(); return; }
              let source;
              try { source = apply(nativeSource.fn, mediaContext, [el]); } catch (e) { return; }
              routes.set(el, { source, handed: false });
              keep(routed, el);
              const b = bus(mediaContext);
              if (!quiet) apply(nativeConnect, source, [b.out]);
              apply(nativeConnect, source, [b.gain]);
              link(b, source, 0);
              for (const type of ['play', 'playing']) apply(listen, el, [type, wake]);
              for (const type of ['pause', 'ended', 'emptied']) apply(listen, el, [type, idle]);
              if (el.paused) idle();
            }
            function retry(el) {
              if (retrying.has(el)) return;
              retrying.add(el);
              const again = () => { if (retrying.delete(el)) route(el); };
              if (mediaContext) apply(listen, mediaContext, ['statechange', again, { once: true }]);
              apply(listen, el, ['timeupdate', again, { once: true }]);
              apply(listen, el, ['playing', again, { once: true }]);
            }
            // Our context runs only while something routed through it plays.
            function wake() { if (mediaContext && mediaContext.state === 'suspended') mediaContext.resume().catch(() => {}); }
            function idle() {
              later(() => {
                if (!mediaContext || mediaContext.state !== 'running') return;
                for (const ref of routed) { const el = ref.deref(); if (el && !el.paused) return; }
                mediaContext.suspend().catch(() => {});
              }, 0);
            }
            // The page routing an element we already routed gets a node that works: our
            // source, handed over through a stream, rather than InvalidStateError.
            function handOver(context, el, r) {
              if (r.handed || !StreamOut || !StreamIn)
                throw new DOMException('Media element is already associated with an audio source node', 'InvalidStateError');
              const out = new StreamOut(mediaContext);
              const node = new StreamIn(context, { mediaStream: out.stream });
              r.handed = true;
              pageOwned.add(el);
              const b = buses.get(mediaContext);
              try { apply(nativeDisconnect, r.source, []); } catch (e) {}
              if (b) b.links.delete(r.source);
              apply(nativeConnect, r.source, [out]);
              defineProperty(node, 'mediaElement', { value: el, enumerable: true, configurable: true });
              return node;
            }
            if (nativeSource) replace(nativeSource.owner, 'createMediaElementSource', 1, function createMediaElementSource(el) {
              const r = el !== null && typeof el === 'object' ? routes.get(el) : undefined;
              if (r && this !== mediaContext && this instanceof RealContext) return handOver(this, el, r);
              const node = apply(nativeSource.fn, this, arguments);
              pageOwned.add(el);
              return node;
            });
            if (MES) {
              const Fake = disguise(function MediaElementAudioSourceNode(context, options) {
                if (new.target === undefined) throw new TypeError("Constructor requires 'new'");
                const el = options && options.mediaElement;
                const r = el !== null && typeof el === 'object' ? routes.get(el) : undefined;
                if (r && context !== mediaContext && context instanceof RealContext) return handOver(context, el, r);
                const node = construct(MES, [context, options], new.target === Fake ? MES : new.target);
                pageOwned.add(el);
                return node;
              }, 'MediaElementAudioSourceNode', 2);
              Object.setPrototypeOf(Fake, Object.getPrototypeOf(MES));
              defineProperty(Fake, 'prototype', { value: MES.prototype, writable: false, enumerable: false, configurable: false });
              defineProperty(MES.prototype, 'constructor', { value: Fake, writable: true, enumerable: false, configurable: true });
              defineProperty(window, 'MediaElementAudioSourceNode', { value: Fake, writable: true, enumerable: false, configurable: true });
            }

            function remember(el) {
              if (!(el instanceof Media)) return;
              if (!seenSet.has(el)) {
                seenSet.add(el); keep(seen, el);
                // An element out of the document never sends its events up to it.
                apply(listen, el, ['playing', () => remember(el)]);
              }
              greet();
              if (armed) route(el);
            }
            replace(Media.prototype, 'play', 0, function play() { remember(this); return apply(nativePlay, this, arguments); });
            // 'playing' too: a CORS-checked element is only known to have loaded once it has data.
            apply(listen, document, ['play', e => remember(e.target), true]);
            apply(listen, document, ['playing', e => remember(e.target), true]);

            function arm(on, wantsQuiet) {
              const q = on && wantsQuiet;
              armed = on;
              if (q !== quiet) silence(q);
              for (const ref of contexts) {
                const context = ref.deref(), b = context && buses.get(context);
                if (!b) continue;
                if (armed) tapInto(context, b); else untap(b);
              }
              if (armed) for (const ref of seen) { const el = ref.deref(); if (el) route(el); }
            }
          }
        })();
        """#
    }
    // swiftlint:enable function_body_length
}
