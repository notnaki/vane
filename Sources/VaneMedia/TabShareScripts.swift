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

    /// MediaSource players' sound, decoded from what the page appends: part of the tap half
    /// (`page`), in its scope. See its own comment.
    static let mediaSource = #"""
    // MARK: MediaSource players
    //
    // WebKit gives a graph silence for MediaSource media, so an MSE player (YouTube, Twitch)
    // is never routed. Chrome captures what such a page plays; here its sound is decoded from
    // what the page itself appends to its audio SourceBuffers, with WebCodecs, and sent in
    // step with the element's own clock, after its volume, as Chrome's capture is. The page's
    // MSE calls run first, untouched — same arguments, same exceptions, same timing — and only
    // then is a copy taken, best-effort, in a later task.
    //
    // Kept per audio SourceBuffer even before a share, so a share that starts mid-play has the
    // sound of what is playing: the compressed frames the page appended (fragmented MP4 or
    // WebM), from ten seconds behind the element up to what it has buffered, 4 MB at most
    // (minutes of audio), and dropped where the page removes them. Unarmed, that is a copy and
    // a header walk per append; nothing is decoded and no decoder exists.
    const MSType = window.MediaSource, MMSType = window.ManagedMediaSource, SBType = window.SourceBuffer;
    const Decoder = window.AudioDecoder, AudioChunk = window.EncodedAudioChunk;
    const isMediaSource = o => !!o && ((MSType && o instanceof MSType) || (MMSType && o instanceof MMSType));
    const mediaSourceURLs = new Map(), buffers = new WeakMap(), sourceBuffers = new WeakMap(), playerOf = new WeakMap();
    const feedOf = new WeakMap(), feeding = [], ownerOf = new WeakMap();
    let parsing = [], ticking = false, offsetOf = null, windowStartOf = null, windowEndOf = null;
    const schedule = s => { if (parsing.push(s) === 1) later(parse, 0); };
    function mediaSourceOf(el) {
      let o = null;
      try { o = el.srcObject; } catch (e) {}
      if (isMediaSource(o)) return o;
      const src = el.currentSrc || el.src, ref = src && src.startsWith('blob:') ? mediaSourceURLs.get(src) : null;
      return (ref && ref.deref()) || null;
    }

    // Bytes, read by hand: nothing the page can patch on a prototype is in the way.
    const fromCharCode = String.fromCharCode, sliceBuffer = ArrayBuffer.prototype.slice, isView = ArrayBuffer.isView;
    const TypedArray = Object.getPrototypeOf(Uint8Array.prototype);
    const getter = (o, n) => { const d = o && Object.getOwnPropertyDescriptor(o, n); return d && d.get; };
    const typedBuffer = getter(TypedArray, 'buffer'), typedOffset = getter(TypedArray, 'byteOffset'), typedLength = getter(TypedArray, 'byteLength');
    const viewBuffer = getter(DataView.prototype, 'buffer'), viewOffset = getter(DataView.prototype, 'byteOffset'), viewLength = getter(DataView.prototype, 'byteLength');
    const float32 = DataView.prototype.getFloat32, float64 = DataView.prototype.getFloat64;
    const u16 = (b, i) => (b[i] << 8) | b[i + 1];
    const u32 = (b, i) => b[i] * 16777216 + ((b[i + 1] << 16) | (b[i + 2] << 8) | b[i + 3]);
    const u64 = (b, i) => u32(b, i) * 4294967296 + u32(b, i + 4);
    const fourcc = (b, i) => fromCharCode(b[i], b[i + 1], b[i + 2], b[i + 3]);
    function joined(a, b) {
      if (!a) return b;
      const out = new Uint8Array(a.length + b.length); out.set(a, 0); out.set(b, a.length); return out;
    }
    function copy(data) {
      let buffer, offset = 0, length;
      if (data instanceof ArrayBuffer) { buffer = data; length = data.byteLength; }
      else if (isView(data)) {
        const dv = data instanceof DataView;
        buffer = apply(dv ? viewBuffer : typedBuffer, data, []);
        offset = apply(dv ? viewOffset : typedOffset, data, []);
        length = apply(dv ? viewLength : typedLength, data, []);
      } else return null;
      return new Uint8Array(apply(sliceBuffer, buffer, [offset, offset + length]));
    }

    // ISO BMFF boxes within [s, e): visit(type, content start, end).
    function boxes(b, s, e, visit) {
      let p = s;
      while (p + 8 <= e) {
        let size = u32(b, p), head = 8;
        if (size === 1) { if (p + 16 > e) return; size = u64(b, p + 8); head = 16; } else if (size === 0) size = e - p;
        if (size < head || p + size > e) return;
        visit(fourcc(b, p + 4), p + head, p + size);
        p += size;
      }
    }
    const aacRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350];
    function aac(asc, rate, channels) {
      if (!asc || asc.length < 2) return null;
      let type = asc[0] >> 3;
      if (type === 31) type = 32 + (((asc[0] & 7) << 3) | (asc[1] >> 5));
      const index = ((asc[0] & 7) << 1) | (asc[1] >> 7);
      return { codec: 'mp4a.40.' + type, sampleRate: aacRates[index] || rate, numberOfChannels: ((asc[1] >> 3) & 15) || channels || 2, description: asc };
    }
    function esds(b, p, e, rate, channels) {
      const descriptor = () => {
        const tag = b[p++]; let length = 0;
        for (let i = 0; i < 4; i++) { const c = b[p++]; length = (length << 7) | (c & 0x7f); if (!(c & 0x80)) break; }
        return { tag, length };
      };
      if (descriptor().tag !== 3) return null;
      p += 2;
      const flags = b[p++];
      if (flags & 0x80) p += 2;
      if (flags & 0x40) p += b[p] + 1;
      if (flags & 0x20) p += 2;
      if (descriptor().tag !== 4) return null;
      const object = b[p]; p += 13;
      if (object === 0x69 || object === 0x6b) return { codec: 'mp3', sampleRate: rate, numberOfChannels: channels || 2 };
      if (object !== 0x40) return null;
      const info = descriptor();
      if (info.tag !== 5 || p + info.length > e) return null;
      return aac(b.slice(p, p + info.length), rate, channels);
    }
    // dOps (big-endian) as the OpusHead WebCodecs takes as Opus's description.
    function dops(b, s) {
      const channels = b[s + 1], family = b[s + 10], head = new Uint8Array(19 + (family ? 2 + channels : 0));
      const magic = 'OpusHead';
      for (let i = 0; i < 8; i++) head[i] = magic.charCodeAt(i);
      head[8] = 1; head[9] = channels;
      head[10] = b[s + 3]; head[11] = b[s + 2];
      head[12] = b[s + 7]; head[13] = b[s + 6]; head[14] = b[s + 5]; head[15] = b[s + 4];
      head[16] = b[s + 9]; head[17] = b[s + 8]; head[18] = family;
      if (family) for (let i = 0; i < 2 + channels; i++) head[19 + i] = b[s + 11 + i];
      return { codec: 'opus', sampleRate: 48000, numberOfChannels: channels, description: head };
    }
    function sampleEntry(b, s, e) {
      const type = fourcc(b, s + 4), end = Math.min(e, s + u32(b, s));
      // Anything else — an encrypted 'enca' among them — is not followed.
      if (type !== 'mp4a' && type !== 'Opus' && type !== '.mp3') return null;
      const version = u16(b, s + 16), channels = u16(b, s + 24), rate = u32(b, s + 32) >>> 16;
      let track = type === '.mp3' ? { codec: 'mp3', sampleRate: rate, numberOfChannels: channels || 2 } : null;
      boxes(b, s + 36 + (version === 1 ? 16 : version === 2 ? 36 : 0), end, (t, cs, ce) => {
        if (t === 'esds' && !track) track = esds(b, cs + 4, ce, rate, channels);
        else if (t === 'dOps' && !track) track = dops(b, cs);
      });
      return track;
    }
    function trak(b, s, e) {
      let id = 0, scale = 0, handler = '', track = null;
      const walk = (s, e) => boxes(b, s, e, (t, cs, ce) => {
        if (t === 'tkhd') id = u32(b, cs + (b[cs] === 1 ? 20 : 12));
        else if (t === 'mdhd') scale = u32(b, cs + (b[cs] === 1 ? 20 : 12));
        else if (t === 'hdlr') handler = fourcc(b, cs + 8);
        else if (t === 'mdia' || t === 'minf' || t === 'stbl') walk(cs, ce);
        else if (t === 'stsd' && !track && u32(b, cs + 4) > 0) track = sampleEntry(b, cs + 8, ce);
      });
      walk(s, e);
      return handler === 'soun' && track && scale ? { id, scale, track } : null;
    }

    // Fragmented MP4: the init segment's sound track, then each moof's samples out of its mdat.
    function Mp4() { this.pending = null; this.at = 0; this.track = null; this.id = 0; this.scale = 0; this.duration = 0; this.size = 0; this.fragment = null; this.next = 0; }
    Mp4.prototype.reset = function () { this.pending = null; this.fragment = null; };
    Mp4.prototype.push = function (bytes, emit) {
      const b = joined(this.pending, bytes);
      let p = 0;
      while (b.length - p >= 8) {
        let size = u32(b, p), head = 8;
        if (size === 1) { if (b.length - p < 16) break; size = u64(b, p + 8); head = 16; }
        // A box this parser cannot follow, or one too big to wait for: start over at the next append.
        if (size < head || size > 64 * 1048576) { this.at += b.length; this.pending = null; this.fragment = null; return; }
        if (b.length - p < size) break;
        const type = fourcc(b, p + 4), box = b.subarray(p, p + size), at = this.at + p;
        if (type === 'moov') this.moov(box, head);
        else if (type === 'moof') this.fragment = this.moof(box, head, at);
        else if (type === 'mdat' && this.fragment) { this.mdat(box, head, at, emit); this.fragment = null; }
        p += size;
      }
      this.at += p;
      this.pending = p < b.length ? b.slice(p) : null;
    };
    Mp4.prototype.moov = function (b, head) {
      let found = null; const defaults = {};
      boxes(b, head, b.length, (t, s, e) => {
        if (t === 'trak' && !found) found = trak(b, s, e);
        else if (t === 'mvex') boxes(b, s, e, (t2, s2) => { if (t2 === 'trex') defaults[u32(b, s2 + 4)] = [u32(b, s2 + 12), u32(b, s2 + 16)]; });
      });
      this.track = found && found.track; this.id = found ? found.id : 0; this.scale = found ? found.scale : 0;
      const d = found && defaults[found.id];
      this.duration = d ? d[0] : 0; this.size = d ? d[1] : 0;
    };
    Mp4.prototype.moof = function (b, head, at) {
      if (!this.track) return null;
      const samples = [];
      boxes(b, head, b.length, (t, s, e) => {
        if (t !== 'traf') return;
        let ours = false, duration = this.duration, size = this.size, time = null, end = at;
        boxes(b, s, e, (t2, s2, e2) => {
          if (t2 === 'tfhd') {
            const flags = (b[s2 + 1] << 16) | (b[s2 + 2] << 8) | b[s2 + 3];
            let p = s2 + 8;
            // An absolute base offset names bytes of a file, not of a stream of appends: not followed.
            ours = u32(b, s2 + 4) === this.id && !(flags & 1);
            if (flags & 2) p += 4;
            if (flags & 8) { duration = u32(b, p); p += 4; }
            if (flags & 0x10) size = u32(b, p);
          } else if (t2 === 'tfdt' && ours) {
            time = b[s2] === 1 ? u64(b, s2 + 4) : u32(b, s2 + 4);
          } else if (t2 === 'trun' && ours) {
            const version = b[s2], flags = (b[s2 + 1] << 16) | (b[s2 + 2] << 8) | b[s2 + 3], count = u32(b, s2 + 4);
            const each = ((flags & 0x100) ? 4 : 0) + ((flags & 0x200) ? 4 : 0) + ((flags & 0x400) ? 4 : 0) + ((flags & 0x800) ? 4 : 0);
            let p = s2 + 8, from = end;
            if (flags & 1) { from = at + (u32(b, p) | 0); p += 4; }
            if (flags & 4) p += 4;
            if (time === null) time = this.next;
            for (let i = 0; i < count && p + each <= e2; i++) {
              let d = duration, n = size, offset = 0;
              if (flags & 0x100) { d = u32(b, p); p += 4; }
              if (flags & 0x200) { n = u32(b, p); p += 4; }
              if (flags & 0x400) p += 4;
              if (flags & 0x800) { offset = version ? (u32(b, p) | 0) : u32(b, p); p += 4; }
              samples.push({ at: from, n, t: (time + offset) / this.scale, d: d / this.scale });
              from += n; time += d;
            }
            end = from;
            this.next = time;
          }
        });
      });
      return samples.length ? { samples, track: this.track } : null;
    };
    Mp4.prototype.mdat = function (b, head, at, emit) {
      const from = at + head, to = at + b.length;
      for (const s of this.fragment.samples) {
        if (s.n > 0 && s.at >= from && s.at + s.n <= to)
          emit({ t: s.t, d: s.d, data: b.slice(s.at - at, s.at - at + s.n), track: this.fragment.track });
      }
    };

    // WebM / Matroska: the first sound track's codec from Tracks, then its (Simple)Blocks,
    // laced or not, timed from their Cluster.
    function vint(b, p, id) {
      const first = b[p];
      if (first === undefined) return null;
      let length = 1, mask = 0x80;
      while (length <= 8 && !(first & mask)) { length++; mask >>= 1; }
      if (length > (id ? 4 : 8) || p + length > b.length) return null;
      let v = id ? first : first & (mask - 1), ones = v === mask - 1;
      for (let i = 1; i < length; i++) { v = v * 256 + b[p + i]; if (b[p + i] !== 255) ones = false; }
      return { length, v, unknown: !id && ones };
    }
    function elements(b, s, e, visit) {
      let p = s;
      while (p < e) {
        const id = vint(b, p, true); if (!id) return;
        const size = vint(b, p + id.length, false); if (!size || size.unknown) return;
        const from = p + id.length + size.length, to = from + size.v;
        if (to > e) return;
        visit(id.v, from, to);
        p = to;
      }
    }
    function uint(b, s, e) { let v = 0; for (let i = s; i < e; i++) v = v * 256 + b[i]; return v; }
    function opusDuration(p) {
      if (!p.length) return 0;
      const toc = p[0], config = toc >> 3, code = toc & 3;
      const size = config < 12 ? [480, 960, 1920, 2880][config & 3] : config < 16 ? [480, 960][config & 1] : [120, 240, 480, 960][config & 3];
      const frames = code === 0 ? 1 : code < 3 ? 2 : (p.length > 1 ? p[1] & 0x3f : 0);
      return frames * size / 48000;
    }
    function Webm() { this.pending = null; this.scale = 1e6; this.track = null; this.number = -1; this.cluster = null; this.defaultDuration = 0; }
    Webm.prototype.reset = function () { this.pending = null; this.cluster = null; };
    Webm.prototype.push = function (bytes, emit) {
      const b = joined(this.pending, bytes);
      let p = 0;
      for (;;) {
        const id = vint(b, p, true); if (!id) break;
        const size = vint(b, p + id.length, false); if (!size) break;
        const from = p + id.length + size.length;
        // Segment and Cluster are stepped into, whatever their size says (often "unknown").
        if (id.v === 0x18538067 || id.v === 0x1F43B675) { if (id.v === 0x1F43B675) this.cluster = null; p = from; continue; }
        if (size.unknown || size.v > 64 * 1048576) { this.pending = null; this.cluster = null; return; }
        const to = from + size.v;
        if (to > b.length) break;
        if (id.v === 0x1549A966) elements(b, from, to, (i, s, e) => { if (i === 0x2AD7B1) this.scale = uint(b, s, e) || 1e6; });
        else if (id.v === 0x1654AE6B) this.tracks(b, from, to);
        else if (id.v === 0xE7) this.cluster = uint(b, from, to);
        else if (id.v === 0xA3) this.block(b, from, to, emit);
        else if (id.v === 0xA0) elements(b, from, to, (i, s, e) => { if (i === 0xA1) this.block(b, s, e, emit); });
        p = to;
      }
      this.pending = p < b.length ? b.slice(p) : null;
    };
    Webm.prototype.tracks = function (b, s, e) {
      this.track = null; this.number = -1;
      elements(b, s, e, (id, from, to) => {
        if (id !== 0xAE || this.track) return;
        let number = -1, type = 0, codec = '', priv = null, rate = 0, channels = 0, encrypted = false, duration = 0;
        elements(b, from, to, (i, cs, ce) => {
          if (i === 0xD7) number = uint(b, cs, ce);
          else if (i === 0x83) type = uint(b, cs, ce);
          else if (i === 0x86) for (let k = cs; k < ce; k++) codec += fromCharCode(b[k]);
          else if (i === 0x63A2) priv = b.slice(cs, ce);
          else if (i === 0x6D80) encrypted = true;
          else if (i === 0x23E383) duration = uint(b, cs, ce);
          else if (i === 0xE1) elements(b, cs, ce, (j, as, ae) => {
            if (j === 0x9F) channels = uint(b, as, ae);
            else if (j === 0xB5) {
              const view = new DataView(b.buffer, b.byteOffset + as, ae - as);
              rate = ae - as === 4 ? apply(float32, view, [0]) : ae - as === 8 ? apply(float64, view, [0]) : 0;
            }
          });
        });
        if (type !== 2 || encrypted) return;
        let track = null;
        if (codec === 'A_OPUS') track = { codec: 'opus', sampleRate: 48000, numberOfChannels: channels || (priv && priv[9]) || 2, description: priv };
        else if (codec.startsWith('A_AAC')) track = aac(priv, rate, channels);
        else if (codec === 'A_VORBIS' || codec === 'A_FLAC') track = { codec: codec === 'A_FLAC' ? 'flac' : 'vorbis', sampleRate: rate, numberOfChannels: channels || 2, description: priv };
        else if (codec === 'A_MPEG/L3') track = { codec: 'mp3', sampleRate: rate, numberOfChannels: channels || 2 };
        if (!track || !(track.sampleRate > 0)) return;
        if (!track.description) delete track.description;
        this.track = track; this.number = number; this.defaultDuration = duration / 1e9;
      });
    };
    Webm.prototype.block = function (b, s, e, emit) {
      const number = vint(b, s, false);
      if (!number || number.v !== this.number || this.cluster === null || !this.track || s + number.length + 3 > e) return;
      let p = s + number.length;
      const relative = (u16(b, p) << 16) >> 16, flags = b[p + 2];
      p += 3;
      let t = (this.cluster + relative) * this.scale / 1e9;
      const lacing = (flags >> 1) & 3, sizes = [];
      if (lacing) {
        const count = b[p++] + 1;
        if (lacing === 1) {
          for (let i = 0; i < count - 1; i++) { let n = 0, c; do { c = b[p++]; n += c; } while (c === 255 && p < e); sizes.push(n); }
        } else if (lacing === 3) {
          let v = vint(b, p, false); if (!v) return;
          p += v.length; let n = v.v; sizes.push(n);
          for (let i = 1; i < count - 1; i++) {
            v = vint(b, p, false); if (!v) return;
            p += v.length; n += v.v - (Math.pow(2, 7 * v.length - 1) - 1); sizes.push(n);
          }
        } else for (let i = 0; i < count - 1; i++) sizes.push((e - p) / count);
      }
      let used = 0;
      for (const n of sizes) used += n;
      sizes.push(e - p - used);
      for (const n of sizes) {
        if (!(n > 0) || p + n > e) return;
        const data = b.slice(p, p + n);
        p += n;
        const d = this.track.codec === 'opus' ? opusDuration(data) : this.defaultDuration || 1024 / this.track.sampleRate;
        emit({ t, d, data, track: this.track });
        t += d;
      }
    };

    // The page's SourceBuffers. An audio one (an audio/* type, or codecs that are all sound)
    // in a container followed here gets a state; anything else, none.
    const soundCodec = /^(mp4a|opus|vorbis|flac|mp3|ac-3|ec-3|alac)/i;
    function containerOf(type) {
      if (typeof type !== 'string') return null;
      const mime = type.split(';')[0].trim().toLowerCase(), m = /codecs\s*=\s*"?([^";]*)/i.exec(type);
      const codecs = m ? m[1].split(',').map(c => c.trim()).filter(c => c) : [];
      const sound = codecs.every(c => soundCodec.test(c)) && (mime.startsWith('audio/') || codecs.length > 0);
      if (!sound) return null;
      return mime.endsWith('/mp4') ? 'mp4' : mime.endsWith('/webm') ? 'webm' : null;
    }
    function follow(ms, sb, type) {
      let s = buffers.get(sb);
      if (!s) {
        s = { ms: new WR(ms), parser: null, frames: [], bytes: 0, queue: [], queued: 0 };
        buffers.set(sb, s);
        let list = sourceBuffers.get(ms);
        if (!list) sourceBuffers.set(ms, list = []);
        list.push(s);
      }
      s.queue.push({ container: containerOf(type) });
      schedule(s);
    }
    function take(s, sb, data) {
      const bytes = copy(data);
      if (!bytes || !bytes.length) return;
      s.queued += bytes.length;
      // A page appending faster than this keeps up (it never should): start over.
      if (s.queued > 32 * 1048576) { s.queue = [{ reset: true }]; s.queued = 0; return; }
      s.queue.push({ bytes, offset: apply(offsetOf, sb, []), from: apply(windowStartOf, sb, []), to: apply(windowEndOf, sb, []) });
      schedule(s);
    }
    function parse() {
      const states = parsing;
      parsing = [];
      for (const s of states) {
        const queue = s.queue;
        s.queue = []; s.queued = 0;
        for (const item of queue) {
          try {
            if (item.container !== undefined) s.parser = item.container === 'mp4' ? new Mp4() : item.container === 'webm' ? new Webm() : null;
            else if (item.reset) { if (s.parser) s.parser.reset(); }
            else if (item.remove) drop(s, f => f.t >= item.remove[0] && f.t < item.remove[1]);
            else if (s.parser) s.parser.push(item.bytes, f => store(s, f, item));
          } catch (e) { if (s.parser) s.parser.reset(); }
        }
        prune(s);
      }
    }
    // Last frame at or before `t`, or -1.
    function search(frames, t) {
      let lo = 0, hi = frames.length - 1, found = -1;
      while (lo <= hi) { const mid = (lo + hi) >> 1; if (frames[mid].t <= t) { found = mid; lo = mid + 1; } else hi = mid - 1; }
      return found;
    }
    // As MSE has it: the append window cuts, and a frame overwrites what was buffered at its time.
    function store(s, f, item) {
      f.t += item.offset;
      if (!isFinite(f.t) || !(f.d > 0) || f.t < item.from - 1e-6 || f.t + f.d > item.to + 1e-6) return;
      const frames = s.frames, last = frames[frames.length - 1];
      if (!last || last.t + last.d / 2 <= f.t) frames.push(f);
      else {
        let i = search(frames, f.t + f.d / 2);
        while (i >= 0 && frames[i].t + frames[i].d > f.t + 1e-6) { s.bytes -= frames[i].data.length; frames.splice(i, 1); i--; }
        frames.splice(i + 1, 0, f);
      }
      s.bytes += f.data.length;
    }
    function drop(s, gone) {
      let j = 0, bytes = 0;
      for (const f of s.frames) if (!gone(f)) { s.frames[j++] = f; bytes += f.data.length; }
      s.frames.length = j; s.bytes = bytes;
    }
    function prune(s) {
      const ms = s.ms.deref(), player = ms && playerOf.get(ms), el = player && player.deref();
      if (el) { const now = el.currentTime; if (s.frames.length && s.frames[0].t + s.frames[0].d < now - 10) drop(s, f => f.t + f.d < now - 10); }
      if (s.bytes > 4 * 1048576) { let n = 0; while (s.bytes > 3 * 1048576 && n < s.frames.length) s.bytes -= s.frames[n++].data.length; s.frames.splice(0, n); }
    }

    if (SBType && Decoder && AudioChunk && (MSType || MMSType)) {
      const sbp = SBType.prototype;
      const nativeAppend = sbp.appendBuffer, nativeRemove = sbp.remove, nativeAbort = sbp.abort, nativeChange = sbp.changeType;
      offsetOf = getter(sbp, 'timestampOffset'); windowStartOf = getter(sbp, 'appendWindowStart'); windowEndOf = getter(sbp, 'appendWindowEnd');
      replace(sbp, 'appendBuffer', 1, function appendBuffer(data) {
        const result = apply(nativeAppend, this, arguments);
        const s = buffers.get(this);
        if (s) { try { take(s, this, data); } catch (e) {} }
        return result;
      });
      if (nativeRemove) replace(sbp, 'remove', 2, function remove(start, end) {
        const result = apply(nativeRemove, this, arguments);
        const s = buffers.get(this);
        if (s && typeof start === 'number' && typeof end === 'number') { s.queue.push({ remove: [start, end] }); schedule(s); }
        return result;
      });
      if (nativeAbort) replace(sbp, 'abort', 0, function abort() {
        const result = apply(nativeAbort, this, arguments);
        const s = buffers.get(this);
        if (s) { s.queue.push({ reset: true }); schedule(s); }
        return result;
      });
      if (nativeChange) replace(sbp, 'changeType', 1, function changeType(type) {
        const result = apply(nativeChange, this, arguments);
        const s = buffers.get(this);
        const ms = ownerOf.get(this);
        try { if (s || (ms && containerOf(type))) follow(s ? s.ms.deref() : ms, this, type); } catch (e) {}
        return result;
      });
      const owners = new Set();
      for (const T of [MSType, MMSType]) {
        for (let p = T && T.prototype; p && p !== Object.prototype; p = Object.getPrototypeOf(p)) {
          if (Object.prototype.hasOwnProperty.call(p, 'addSourceBuffer')) { owners.add(p); break; }
        }
      }
      for (const owner of owners) {
        const nativeAdd = owner.addSourceBuffer, nativeRemoveBuffer = owner.removeSourceBuffer;
        replace(owner, 'addSourceBuffer', 1, function addSourceBuffer(type) {
          const sb = apply(nativeAdd, this, arguments);
          try { ownerOf.set(sb, this); if (containerOf(type)) follow(this, sb, type); } catch (e) {}
          return sb;
        });
        if (nativeRemoveBuffer) replace(owner, 'removeSourceBuffer', 1, function removeSourceBuffer(sb) {
          const result = apply(nativeRemoveBuffer, this, arguments);
          const s = sb && buffers.get(sb), list = sourceBuffers.get(this);
          if (s && list) { const i = list.indexOf(s); if (i >= 0) list.splice(i, 1); }
          return result;
        });
      }
    }

    // The players. A feed per element, while armed: its audio SourceBuffer's frames decoded a
    // little ahead of the element, and sent as the element reaches them — after its volume,
    // silent when it is muted, starting over at a seek, a loop or a pause, and resampled by
    // its playback rate (so 2× is heard at 2×, its pitch with it).
    const decoderSupported = Decoder && Decoder.isConfigSupported;
    function config(track) {
      const c = { codec: track.codec, sampleRate: track.sampleRate, numberOfChannels: track.numberOfChannels };
      if (track.description) c.description = track.description;
      return c;
    }
    function usable(track) {
      if (track.ok !== undefined) return track.ok;
      track.ok = null;
      try { apply(decoderSupported, Decoder, [config(track)]).then(r => { track.ok = !!(r && r.supported); }, () => { track.ok = false; }); }
      catch (e) { track.ok = false; }
      return null;
    }
    function feedMedia(el) {
      if (!Decoder || !(el instanceof Media)) return false;
      const ms = mediaSourceOf(el);
      if (!ms) return false;
      playerOf.set(ms, new WR(el));
      if (!armed || drmFrame || drm.has(el) || pageOwned.has(el)) return true;
      try { if (el.mediaKeys || el.webkitKeys) return true; } catch (e) {}
      let f = feedOf.get(el);
      if (!f) {
        f = { el, ms: null, n: -1, live: false, decoder: null, track: null, buffer: null, at: 0, pcm: [], to: null, media: 0, wall: 0, restart: true, errors: 0 };
        feedOwners.add(f);
        feedOf.set(el, f);
        keep(feeding, f);
        for (const type of ['seeking', 'pause', 'emptied', 'ratechange', 'ended']) apply(listen, el, [type, () => { f.restart = true; }]);
      }
      f.ms = new WR(ms);
      f.restart = true;
      if (!ticking) { ticking = true; later(tick, 20); }
      return true;
    }
    function tick() {
      let busy = false;
      for (const ref of feeding) {
        const f = ref.deref();
        if (!f) continue;
        try { if (step(f)) busy = true; else rest(f); } catch (e) { rest(f); }
      }
      ticking = busy && armed;
      if (ticking) later(tick, 20);
    }
    function rest(f) {
      f.live = false; f.n = -1; f.to = null; f.pcm = []; f.restart = true;
    }
    function unfeed(f) {
      rest(f);
      try { if (f.decoder && f.decoder.state !== 'closed') f.decoder.close(); } catch (e) {}
      f.decoder = null; f.track = null; f.buffer = null;
    }
    function step(f) {
      const el = f.el, ms = f.ms && f.ms.deref();
      if (!armed || !ms || el.paused || el.ended || el.readyState < 2 || mediaSourceOf(el) !== ms || pageOwned.has(el) || drm.has(el)) return false;
      const now = el.currentTime, rate = el.playbackRate, wall = apply(clock, performance, []) / 1000;
      if (!(rate > 0)) return false;
      const list = sourceBuffers.get(ms);
      let buffer = null;
      for (const s of list || []) {
        if (!s.parser && !s.frames.length) continue;
        const i = search(s.frames, now), f0 = s.frames[i];
        if (f0 && f0.t + f0.d + 0.5 >= now) { buffer = s; break; }
        buffer = buffer || s;
      }
      if (!buffer) return true;
      // A jump of the element's own (a seek, a loop) that no event announced starts over too.
      if (f.to !== null && Math.abs(now - (f.media + (wall - f.wall) * rate)) > 0.25) f.restart = true;
      f.media = now; f.wall = wall;
      if (f.restart || f.buffer !== buffer) {
        f.restart = false; f.buffer = buffer; f.pcm = []; f.to = now;
        const i = search(buffer.frames, now);
        // One frame early: the decoder's warm-up.
        f.at = i > 0 ? buffer.frames[i - 1].t : now;
        try { if (f.decoder && f.decoder.state === 'configured') f.decoder.reset(); } catch (e) {}
        f.track = null;
      }
      // Fallen behind (a busy page): on from now rather than late.
      if (f.to < now - 0.25) f.to = now - 0.05;
      f.live = true;
      decode(f, now + 0.5);
      emit(f, now + 0.1, rate);
      return true;
    }
    function decode(f, until) {
      const frames = f.buffer.frames;
      let i = search(frames, f.at - 1e-6) + 1;
      for (; i < frames.length && frames[i].t < until; i++) {
        const fr = frames[i];
        if (fr.t < f.at - 1e-6) continue;
        if (fr.track !== f.track) {
          const ok = usable(fr.track);
          if (ok === null) return;
          if (!ok) { f.at = fr.t + 1e-6; continue; }
          if (!f.decoder || f.decoder.state === 'closed') f.decoder = decoder(f);
          try { f.decoder.configure(config(fr.track)); } catch (e) { fr.track.ok = false; continue; }
          f.track = fr.track;
        }
        if (f.decoder.decodeQueueSize > 16) return;
        try { f.decoder.decode(new AudioChunk({ type: 'key', timestamp: Math.round(fr.t * 1e6), duration: Math.round(fr.d * 1e6), data: fr.data })); } catch (e) {}
        f.at = fr.t + 1e-6;
      }
    }
    function decoder(f) {
      return new Decoder({
        output: data => {
          try {
            const n = data.numberOfFrames, channels = data.numberOfChannels, l = new Float32Array(n);
            let r = l;
            try {
              data.copyTo(l, { planeIndex: 0, format: 'f32-planar' });
              if (channels > 1) { r = new Float32Array(n); data.copyTo(r, { planeIndex: 1, format: 'f32-planar' }); }
            } catch (e) {
              // No conversion: interleaved floats, taken apart here.
              if (data.format !== 'f32') throw e;
              const all = new Float32Array(n * channels);
              data.copyTo(all, { planeIndex: 0 });
              if (channels > 1) r = new Float32Array(n);
              for (let i = 0; i < n; i++) { l[i] = all[i * channels]; if (channels > 1) r[i] = all[i * channels + 1]; }
            }
            if (f.decoder && f.to !== null) f.pcm.push({ t: data.timestamp / 1e6, rate: data.sampleRate, n, l, r });
          } catch (e) {} finally { try { data.close(); } catch (e) {} }
        },
        // A stream this decoder cannot take: given up on after a few tries.
        error: () => { f.decoder = null; if (f.track && ++f.errors > 4) f.track.ok = false; f.track = null; f.restart = true; },
      });
    }
    function emit(f, until, rate) {
      const el = f.el, gain = el.muted ? 0 : el.volume;
      for (let sent = 0; f.to < until && f.pcm.length && sent < 8;) {
        const seg = f.pcm[0], end = seg.t + seg.n / seg.rate;
        if (end <= f.to + 1e-4) { f.pcm.shift(); continue; }
        let a = Math.round((f.to - seg.t) * seg.rate);
        // A hole in what was appended: on to the next sound, not silence in its place.
        if (a < 0) { if (seg.t >= until) break; f.to = seg.t; a = 0; }
        const b = Math.min(seg.n, a + 4800, Math.round((until - seg.t) * seg.rate));
        if (b <= a) break;
        if (f.n < 0) { f.n = slot(f); if (f.n < 0) return; announce(f.n); }
        pcm(f.n, Math.round(seg.rate * rate), seg.l.subarray(a, b), seg.r.subarray(a, b), gain);
        f.to = seg.t + b / seg.rate;
        sent++;
      }
    }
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
          // Rejects only once the time is up, and inside the race, so the page never sees an
          // `unhandledrejection` of ours whichever side wins.
          function deadline(ms, promise) {
            return Promise.race([promise, new Promise((_, reject) => later(() => reject(new Error('timeout')), ms))]);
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
              // clone has stopped; the picture alone stops once its tracks all have. Stopped
              // means stopped here: a track the page transferred to a worker reads `ended` in
              // the page but is still pulling frames there, so it counts as live until its
              // worker stops it (the generator then reports it gone).
              replace(T, 'stop', 0, function stop() {
                const d = dressed.get(this), live = d && !d.stopped;
                const result = apply(native.stop, this, arguments);
                if (live) {
                  d.stopped = true;
                  if (d.video && d.share.tracks.every(t => { const x = dressed.get(t); return !x.video || x.stopped; })) videoDone(d.share);
                  settle(d.share);
                }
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
              dressed.set(track, { share, video, stopped: false });
              share.tracks.push(track);
            }
            function settle(share) {
              if (shares.get(share.id) !== share) return;
              if (share.tracks.every(t => { const d = dressed.get(t); return d.stopped || (d.video && share.videoGone); })) end(share.id, true, false);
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
                await deadline(2000, context.audioWorklet.addModule(blob(`${VaneMix.toString()}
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
              // No click: exactly what WebKit says to a call with no gesture, decided here and
              // now, so nothing waits on native to say so.
              if (!activated) return apply(original, self, [options]);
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
            const entriesByType = Performance.prototype.getEntriesByType, clock = Performance.prototype.now;
            const corsOf = Object.getOwnPropertyDescriptor(Media.prototype, 'crossOrigin').get;
            const token = Array.from(crypto.getRandomValues(new Uint32Array(2)), n => n.toString(16).padStart(8, '0')).join('');
            // Real AudioContexts only: an OfflineAudioContext renders to a buffer, never the speakers.
            const buses = new WeakMap(), contexts = [], seen = [], seenSet = new WeakSet();
            const routes = new WeakMap(), routed = [], pageOwned = new WeakSet(), drm = new WeakSet(), retrying = new WeakSet();
            // The source an element was first weighed with while armed, and the elements that
            // have since moved on to another: see `route`.
            const considered = new WeakMap(), fickle = new WeakSet();
            // Whether each element's current load was asked for with CORS, as it started.
            const corsAtLoad = new WeakMap();
            // The mixer on the far end keeps eight graphs per frame apart; a graph (or a
            // MediaSource player, `feeds`) holds one of these numbers only while it is heard.
            const slots = [], feedOwners = new WeakSet();
            let armed = false, quiet = false, greeted = false, backoff = 0, drmFrame = false, mediaContext = null, moduleURL = null;
            // Told to stop (any message), it returns false and the node is let go of.
            const tapSource = `registerProcessor('vane-tab-share-tap', class extends AudioWorkletProcessor {
              constructor() { super(); this.l = []; this.r = []; this.n = 0; this.on = true; this.port.onmessage = () => { this.on = false; }; }
              process([input]) {
                if (!this.on) return false;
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
                      tap: null, silent: null, loading: false, loaded: false, n: -1 };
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
            // Whether `owner` (a context, or a MediaSource player's feed) still holds slot `i`.
            function holds(owner, i) {
              if (feedOwners.has(owner)) return owner.n === i && owner.live;
              const o = buses.get(owner);
              return !!o && o.n === i && (!!o.tap || o.loading) && owner.state !== 'closed';
            }
            function slot(owner) {
              for (let i = 0; i < 8; i++) {
                const other = slots[i] && slots[i].deref();
                if (!other || other === owner || !holds(other, i)) { slots[i] = new WR(owner); return i; }
              }
              return -1;
            }
            // Native forwards samples only for a number the frame said it is using.
            function announce(n) { post({ op: 'graph', token, ctx: n }).catch(() => {}); }
            function pcm(n, rate, left, right, gain) {
              if (!armed || n < 0) return;
              const count = left.length, out = new Int16Array(count * 2);
              for (let i = 0; i < count; i++) {
                out[2 * i] = Math.max(-1, Math.min(1, left[i] * gain)) * 32767;
                out[2 * i + 1] = Math.max(-1, Math.min(1, right[i] * gain)) * 32767;
              }
              post({ op: 'pcm', token, ctx: n, sr: rate, data: toBase64.call(new Uint8Array(out.buffer)) }).catch(() => {});
            }
            function send(context, left, right) {
              const b = buses.get(context);
              if (b) pcm(b.n, context.sampleRate, left, right, 1);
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
              if ((b.n = slot(context)) < 0) return;
              const attach = node => { apply(nativeConnect, b.gain, [node]); b.tap = node; announce(b.n); };
              // A page whose CSP refuses blob worklets still gets heard, on the main thread.
              const fallback = () => {
                if (!armed || b.tap) return;
                const node = context.createScriptProcessor(2048, 2, 2);
                node.onaudioprocess = e => send(context, e.inputBuffer.getChannelData(0), e.inputBuffer.getChannelData(1));
                const silent = new Gain(context, { gain: 0 });
                apply(nativeConnect, node, [silent]); apply(nativeConnect, silent, [b.out]);
                b.silent = silent;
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
              deadline(2000, context.audioWorklet.addModule(moduleURL))
                .then(() => { b.loaded = true; b.loading = false; make(); }, () => { b.loading = false; fallback(); });
            }
            // A tap is made per share and ended with it, never left running: the worklet is
            // told to stop (its process returns false, so it is collected), a script processor
            // is taken off the speakers that pulled it.
            function untap(b) {
              const node = b.tap;
              if (!node) return;
              b.tap = null;
              try { apply(nativeDisconnect, b.gain, [node]); } catch (e) {}
              try {
                if (node.port) { node.port.onmessage = null; node.port.postMessage(0); }
                else { node.onaudioprocess = null; apply(nativeDisconnect, node, []); }
              } catch (e) {}
              if (b.silent) { try { apply(nativeDisconnect, b.silent, []); } catch (e) {} b.silent = null; }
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
            // A CORS-checked load is one asked for with CORS from its start: `crossOrigin` set
            // after the load began — in the page's own loadstart handler, say — does not make
            // it one. Each loadstart is read once, at the first listener of ours it reaches
            // (the document's, in capture, for an element in the document).
            const loadsRead = new WeakSet();
            const loadStarted = e => {
              if (!(e.target instanceof Media) || loadsRead.has(e)) return;
              loadsRead.add(e);
              corsAtLoad.set(e.target, apply(corsOf, e.target, []));
            };
            apply(listen, document, ['loadstart', loadStarted, true]);

            \#(mediaSource)

            // Blob URLs this frame made from a Blob: the only blob: media WebKit hands a graph
            // samples for. One made for a MediaSource or ManagedMediaSource (YouTube, every
            // MSE player) plays to the speakers but gives a graph silence — measured — so it
            // is never routed; its sound is decoded from what the page appends instead
            // (`feedMedia`). A blob URL from anywhere else (a worker, another frame) is left
            // alone. Kept after a revoke: pages revoke as soon as the element has the URL.
            // The newest 4096.
            const fromBlob = new Map(), BlobType = Blob, nativeObjectURL = URL.createObjectURL;
            replace(URL, 'createObjectURL', 1, function createObjectURL(object) {
              const url = apply(nativeObjectURL, this, arguments);
              if (object instanceof BlobType) {
                fromBlob.set(url, true);
                if (fromBlob.size > 4096) fromBlob.delete(fromBlob.keys().next().value);
              } else if (isMediaSource(object)) {
                mediaSourceURLs.set(url, new WR(object));
                if (mediaSourceURLs.size > 256) mediaSourceURLs.delete(mediaSourceURLs.keys().next().value);
              }
              return url;
            });

            const hls = /\.m3u8?$/i, hlsType = /mpegurl/i;
            const isMediaLoad = e => e.initiatorType === 'audio' || e.initiatorType === 'video';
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
            // A same-origin file is in the graph only if every hop of its load stayed in this
            // origin, which WebKit would otherwise treat as cross-origin and hand the graph
            // silence for. The element's own load says so, with no request of ours: its
            // Resource Timing entries carry their timings only when every hop was same-origin
            // or allowed by Timing-Allow-Origin — so a redirect of any kind (which TAO would
            // let through) and a service worker (which may answer with another origin's
            // response) are refused too. Undecided (undefined) until it has data; false on doubt.
            function sameOriginFile(el, url) {
              if (el.readyState < 2 || el.error) return undefined;
              let entries = [];
              try { entries = apply(entriesByName, performance, [url.href]); } catch (e) {}
              const loads = entries.filter(isMediaLoad);
              if (!loads.length) return false;
              if (!loads.every(e => e.redirectStart === 0 && e.workerStart === 0 && e.requestStart > 0 && e.responseStart > 0)) return false;
              return !streamed(el, url, loads);
            }
            // Native HLS at a URL that does not say so (no .m3u8, no type): the element's
            // URL is a playlist, and it goes on to load segments under other names — media
            // loads, begun after its own, that no media element in the frame names. Measured.
            // On doubt (another element's untraceable load), it is not routed.
            function streamed(el, url, loads) {
              let start = Infinity;
              for (const e of loads) start = Math.min(start, e.startTime);
              const named = new Set([url.href]);
              const name = m => { if (m !== el) { named.add(m.currentSrc); named.add(m.src); } };
              for (const ref of seen) { const m = ref.deref(); if (m) name(m); }
              try { for (const m of document.querySelectorAll('audio, video')) name(m); } catch (e) {}
              let all;
              try { all = apply(entriesByType, performance, ['resource']); } catch (e) { return true; }
              return all.some(e => isMediaLoad(e) && e.startTime >= start && !named.has(e.name));
            }
            // Whether WebKit hands the graph this element's samples: true, false, or (for one
            // still loading) not yet.
            function allowed(el) {
              const url = clear(el);
              if (!url) return false;
              // A data: URL, or a clip shorter than a second, is most often an autoplay unlock
              // played ahead of the real source; routed, the element would stay routed into
              // whatever it plays next (see `route`). Left alone.
              if (url.protocol === 'data:') return false;
              if (!(el.duration >= 1)) return el.readyState < 1 && !el.error ? undefined : false;
              if (url.protocol === 'blob:') return fromBlob.has(el.currentSrc || el.src);
              const cors = corsAtLoad.get(el);
              if (cors !== undefined && cors !== null && apply(corsOf, el, []) !== null && el.readyState > 0 && !el.error) return true;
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
            // An element is weighed once per source. Routing is for good, so one that has
            // shown it moves between sources (an unlock clip, then the real one; a playlist)
            // after Vane first weighed it is never routed: its next source might be one WebKit
            // gives a graph silence for. Residual: an element routed on its first source that
            // later loads a cross-origin one without CORS is silenced.
            async function route(el) {
              if (routes.has(el) || !armed || fickle.has(el)) return;
              // A MediaSource player is heard through what it appends, never routed.
              if (feedMedia(el) || !nativeSource) return;
              const src = el.currentSrc || el.src;
              if (src) {
                const was = considered.get(el);
                if (was === undefined) considered.set(el, src);
                else if (was !== src) { fickle.add(el); return; }
              }
              const verdict = allowed(el);
              if (verdict === undefined) { retry(el); return; }
              if (verdict !== true || !context()) return;
              // Routing into a context that is not running would silence the element for the
              // user. One that will not start yet (no click, a busy Mac) is tried again when
              // it changes state or the element plays on, never given up on.
              if (mediaContext.state !== 'running') await within(1000, mediaContext.resume().catch(() => {}));
              if (routes.has(el) || !armed || (el.currentSrc || el.src) !== src || allowed(el) !== true) return;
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
                // An element out of the document never sends its events up to it. Its load
                // has usually just been asked for (the src set in this same task), so its
                // loadstart is still to come.
                apply(listen, el, ['playing', () => remember(el)]);
                apply(listen, el, ['loadstart', loadStarted]);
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
              if (!armed) for (const ref of feeding) { const f = ref.deref(); if (f) unfeed(f); }
              if (armed) for (const ref of seen) { const el = ref.deref(); if (el) route(el); }
            }
          }
        })();
        """#
    }
    // swiftlint:enable function_body_length
}
