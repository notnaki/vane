extension TabShareScripts {
    /// Media files' sound, read and decoded by Vane: part of the tap half (`page`), in its
    /// scope, after `mediaSource`. See its own comment.
    static let mediaFile = #"""
    // MARK: Media files
    //
    // An element playing a file is heard the way an MSE player is: Vane reads the file itself -
    // ranges near the playhead - demuxes it, decodes it with WebCodecs and sends it in step
    // with the element, after its volume and mute. The element is never touched: its sound,
    // its sink, its volume and its autoplay state stay the page's. A file Vane cannot read (a
    // cross-origin one without CORS, a CSP that refuses the read) or does not know the shape of
    // is not heard in the share; nothing else changes. Read only while armed: an unshared page
    // never sees a request of Vane's.
    //
    // Files: MP4/M4A/MOV (sample tables, or fragments), MP3, ADTS AAC, WAV (PCM), WebM/Matroska
    // (Cues, or read on from its Clusters), Ogg Opus. The bytes come from the Blob behind a
    // blob: URL this frame made, or a fetch: CORS mode, the element's own credentials mode,
    // the HTTP cache's default.
    const nativeFetch = window.fetch, ResponseProto = window.Response && Response.prototype;
    const statusOf = getter(ResponseProto, 'status'), headersOf = getter(ResponseProto, 'headers'), bodyOf = getter(ResponseProto, 'body');
    const bufferOf = ResponseProto && ResponseProto.arrayBuffer, headerGet = window.Headers && Headers.prototype.get;
    const lockStream = window.ReadableStream && ReadableStream.prototype.getReader;
    const StreamReader = window.ReadableStreamDefaultReader && ReadableStreamDefaultReader.prototype;
    const readStream = StreamReader && StreamReader.read, cancelStream = StreamReader && StreamReader.cancel;
    const blobSlice = Blob.prototype.slice, blobBytes = Blob.prototype.arrayBuffer, blobSize = getter(Blob.prototype, 'size'), blobType = getter(Blob.prototype, 'type');
    const le16 = (b, i) => b[i] | (b[i + 1] << 8), le32 = (b, i) => (b[i] | (b[i + 1] << 8) | (b[i + 2] << 16)) + b[i + 3] * 16777216;
    const fileItem = { offset: 0, from: -Infinity, to: Infinity };
    const AbortType = window.AbortController, abortProto = AbortType && AbortType.prototype;
    const signalOf = getter(abortProto, 'signal'), abortReads = abortProto && abortProto.abort;
    // The most of a file read whole, from a server without ranges. A bigger one is given up on.
    const wholeLimit = 32 * 1048576;
    // Files never read once (no CORS, a CSP, a redirect to another origin), or too big without
    // ranges: not asked for again by this document. And files that were read, by how: 'ranges'
    // or 'whole'. One of those that fails later is the network's doing. The newest 1024 of each.
    const refused = new Set(), known = new Map();
    function capped(list) { if (list.size > 1024) list.delete(list.keys().next().value); }

    // Blob URLs this frame made, for the Blob behind them: pages revoke the URL, and drop the
    // Blob, as soon as the element has it. A media Blob (by its type) is held for ten seconds,
    // then only while an element has it for its source (`hold`); any other only weakly. The
    // newest 4096.
    const blobs = new Map(), heldBlob = new WeakMap(), mediaBlob = /^(audio|video)\//i;
    let sweeping = false;
    function noteBlob(url, blob) {
      const now = apply(clock, performance, []);
      let type = '';
      try { type = String(apply(blobType, blob, [])); } catch (e) {}
      blobs.set(url, { strong: mediaBlob.test(type) ? blob : null, weak: new WR(blob), at: now });
      if (blobs.size > 4096) blobs.delete(blobs.keys().next().value);
      if (!sweeping && mediaBlob.test(type)) { sweeping = true; later(sweep, 10000); }
    }
    // Lets go of the Blobs held for ten seconds, and comes back for the next one's.
    function sweep() {
      const now = apply(clock, performance, []);
      sweeping = false;
      for (const b of blobs.values()) {
        if (!b.strong) continue;
        const left = b.at + 10000 - now;
        if (left > 0) { sweeping = true; later(sweep, left); return; }
        b.strong = null;
      }
    }
    function blobFor(el, url) {
      const held = heldBlob.get(el);
      if (held && held.url === url) return held.blob;
      const b = blobs.get(url), blob = b && (b.strong || b.weak.deref());
      if (blob) heldBlob.set(el, { url, blob }); else heldBlob.delete(el);
      return blob || null;
    }
    // At each change of an element's source: its Blob held, the last one's (and what was read of
    // it) let go. With no source at all (`networkState` empty) `currentSrc` still names the last.
    function hold(el) {
      let src = el.networkState ? el.currentSrc || el.src : el.src;
      try { if (el.srcObject) src = ''; } catch (e) {}
      const F = files.get(el);
      if (F && F.src !== src) { retire(F); files.delete(el); }
      if (src && src.startsWith('blob:') && !mediaSourceURLs.has(src)) blobFor(el, src);
      else heldBlob.delete(el);
    }

    // Byte ranges of one file. A server without ranges sends the whole file: up to 32 MB is
    // kept, a bigger one given up on. `down`: the last read failed on its way here, not in what
    // it held. `blocked`: not to be read, now or later.
    function Reader(url, credentials, blob) {
      this.url = url; this.credentials = credentials; this.blob = blob; this.whole = null;
      this.size = blob ? apply(blobSize, blob, []) : -1; this.down = false; this.blocked = false; this.closed = false;
      this.abort = AbortType && !blob ? new AbortType() : null;
    }
    // The share is over, or the element plays something else: reads still running stop.
    Reader.prototype.close = function () {
      this.closed = true; this.whole = null;
      try { if (this.abort) apply(abortReads, this.abort, []); } catch (e) {}
    };
    Reader.prototype.request = function (range) {
      const init = { method: 'GET', mode: 'cors', credentials: this.credentials, cache: 'default', redirect: 'follow' };
      if (range) init.headers = { Range: range };
      if (this.abort) init.signal = apply(signalOf, this.abort, []);
      return apply(nativeFetch, window, [this.url, init]);
    };
    Reader.prototype.read = async function (a, b) {
      if (this.size >= 0) b = Math.min(b, this.size);
      if (!(b > a)) return new Uint8Array(0);
      if (this.blob) return new Uint8Array(await apply(blobBytes, apply(blobSlice, this.blob, [a, b]), []));
      if (this.whole) return this.whole.subarray(a, b);
      this.down = true;
      const bytes = await this.load(a, b);
      this.down = false;
      return bytes;
    };
    Reader.prototype.load = async function (a, b) {
      const how = known.get(this.url);
      let response;
      try {
        try { response = await this.request('bytes=' + a + '-' + (b - 1)); }
        // A cross-origin server that refuses a Range preflight may still serve the file whole;
        // one that has answered ranges is only out of reach for now.
        catch (e) { if (how === 'ranges' || this.closed) throw e; response = await this.request(null); }
      } catch (e) { this.blocked = !how && !this.closed; throw e; }
      const status = apply(statusOf, response, []), headers = apply(headersOf, response, []);
      if (status === 416) return new Uint8Array(0);
      if (status === 206) {
        known.set(this.url, 'ranges'); capped(known);
        const m = /^bytes (\d+)-\d+\/(\d+)/.exec(apply(headerGet, headers, ['content-range']) || '');
        if (m && +m[1] !== a) throw new Error('range');
        if (m) this.size = +m[2];
        return new Uint8Array(await apply(bufferOf, response, []));
      }
      const stream = apply(lockStream, apply(bodyOf, response, []), []);
      const refuse = why => { apply(cancelStream, stream, []).catch(() => {}); throw new Error(why); };
      if (status !== 200) refuse('status');
      // The whole file, from a server that answers ranges: a hiccup, not to be read through.
      if (how === 'ranges') refuse('range');
      const tooBig = () => { this.blocked = true; refuse('size'); };
      if (+apply(headerGet, headers, ['content-length']) > wholeLimit) tooBig();
      known.set(this.url, 'whole'); capped(known);
      const parts = [];
      let got = 0;
      for (;;) {
        const part = await apply(readStream, stream, []);
        if (part.done) break;
        parts.push(part.value);
        got += part.value.length;
        if (got > wholeLimit) tooBig();
      }
      this.whole = concat(parts); this.size = got;
      return this.whole.subarray(a, b);
    };

    // Every demuxer here: `track`, `locate(t)` -> a byte offset to read from for time t,
    // `reset(at, t)` before reading from there, `range(at)` -> [from, to) to read next, and
    // `push(bytes, from, emit)` with what was read.

    // WAV: PCM, cut into 4096-sample frames, converted to floats as they are played.
    function Wav(b) {
      let p = 12, fmt = null;
      this.track = null;
      while (p + 8 <= b.length) {
        const id = fourcc(b, p), size = le32(b, p + 4);
        if (id === 'fmt ' && p + 24 <= b.length) {
          fmt = { tag: le16(b, p + 8), channels: le16(b, p + 10), rate: le32(b, p + 12), align: le16(b, p + 20), bits: le16(b, p + 22) };
          if (fmt.tag === 0xFFFE && size >= 40 && p + 34 <= b.length) fmt.tag = le16(b, p + 32);
        } else if (id === 'data') { this.start = p + 8; this.end = size > 0 && size < 0xFFFFFFFF ? this.start + size : Infinity; break; }
        p += 8 + size + (size & 1);
      }
      if (!fmt || this.start === undefined || !fmt.channels || !fmt.rate || !fmt.align) return;
      const int = fmt.tag === 1 && (fmt.bits === 8 || fmt.bits === 16 || fmt.bits === 24 || fmt.bits === 32);
      const float = fmt.tag === 3 && (fmt.bits === 32 || fmt.bits === 64);
      if (!(int || float) || fmt.align !== fmt.channels * fmt.bits / 8) return;
      this.fmt = fmt; this.pending = null; this.at = this.start;
      this.track = { pcm: fmt, sampleRate: fmt.rate, numberOfChannels: fmt.channels };
    }
    Wav.prototype.locate = function (t) { return this.start + Math.max(0, Math.floor(t * this.fmt.rate)) * this.fmt.align; };
    Wav.prototype.reset = function (at) { this.pending = null; this.at = at; };
    Wav.prototype.range = function (at) { return [at, Math.min(this.end, at + Math.min(1048576, this.fmt.rate * this.fmt.align))]; };
    Wav.prototype.push = function (bytes, from, emit) {
      const b = joined(this.pending, bytes), fmt = this.fmt, frame = 4096 * fmt.align;
      let p = 0;
      for (; b.length - p >= fmt.align; p += frame) {
        const n = Math.min(frame, b.length - p - (b.length - p) % fmt.align);
        emit({ t: (this.at + p - this.start) / fmt.align / fmt.rate, d: n / fmt.align / fmt.rate, data: b.slice(p, p + n), track: this.track });
        if (n < frame) { p += n; break; }
      }
      p = Math.min(p, b.length);
      this.at += p;
      this.pending = p < b.length ? b.slice(p) : null;
    };
    // A WAV frame's samples as floats: left, and right (or left again).
    function pcmOf(fr) {
      const fmt = fr.track.pcm, b = fr.data, n = b.length / fmt.align | 0, view = new DataView(b.buffer, b.byteOffset, b.length);
      const l = new Float32Array(n), r = fmt.channels > 1 ? new Float32Array(n) : l, size = fmt.bits / 8;
      const at = (i, c) => {
        const o = i * fmt.align + c * size;
        if (fmt.tag === 3) return size === 4 ? view.getFloat32(o, true) : view.getFloat64(o, true);
        if (size === 1) return (b[o] - 128) / 128;
        if (size === 2) return view.getInt16(o, true) / 32768;
        if (size === 3) return (((b[o] | (b[o + 1] << 8) | (b[o + 2] << 16)) << 8) >> 8) / 8388608;
        return view.getInt32(o, true) / 2147483648;
      };
      for (let i = 0; i < n; i++) { l[i] = at(i, 0); if (r !== l) r[i] = at(i, 1); }
      return { t: fr.t, rate: fmt.rate, n, l, r };
    }

    // MP3 and ADTS AAC: self-synchronising frames. A seek lands on an estimate (the Xing
    // table of contents, else the bitrate) and syncs on two frames in a row.
    const mpegRates = [[11025, 12000, 8000], null, [22050, 24000, 16000], [44100, 48000, 32000]];
    const mpegKbps = [[0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320], [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]];
    function mpeg(b, p) {
      if (p + 4 > b.length || b[p] !== 0xFF || (b[p + 1] & 0xE0) !== 0xE0) return null;
      const version = (b[p + 1] >> 3) & 3, layer = (b[p + 1] >> 1) & 3, bi = b[p + 2] >> 4, ri = (b[p + 2] >> 2) & 3;
      // Layer III only.
      if (version === 1 || layer !== 1 || bi === 0 || bi === 15 || ri === 3) return null;
      const rate = mpegRates[version][ri], kbps = mpegKbps[version === 3 ? 0 : 1][bi], spf = version === 3 ? 1152 : 576;
      return { rate, channels: (b[p + 3] >> 6) === 3 ? 1 : 2, size: Math.floor(spf / 8 * kbps * 1000 / rate) + ((b[p + 2] >> 1) & 1),
               head: 0, spf, kbps, kind: version };
    }
    function adts(b, p) {
      if (p + 7 > b.length || b[p] !== 0xFF || (b[p + 1] & 0xF6) !== 0xF0) return null;
      const profile = b[p + 2] >> 6, fi = (b[p + 2] >> 2) & 15, ch = ((b[p + 2] & 1) << 2) | (b[p + 3] >> 6);
      const size = ((b[p + 3] & 3) << 11) | (b[p + 4] << 3) | (b[p + 5] >> 5), head = (b[p + 1] & 1) ? 7 : 9;
      if (!aacRates[fi] || size <= head) return null;
      return { rate: aacRates[fi], channels: ch || 2, size, head, spf: 1024 * ((b[p + 6] & 3) + 1), kind: 16 + fi,
               asc: new Uint8Array([((profile + 1) << 3) | (fi >> 1), ((fi & 1) << 7) | (ch << 3)]), profile };
    }
    // A frame at p that the next frame follows, alike.
    function synced(b, p, read) {
      const h = read(b, p);
      if (!h) return null;
      const next = p + h.size;
      if (next + 4 > b.length) return null;
      const g = read(b, next);
      return g && g.kind === h.kind && g.rate === h.rate ? h : null;
    }
    function Frames(b, start, size) {
      this.track = null;
      let p = start, read = null, h = null;
      for (const r of [mpeg, adts]) {
        for (p = start; p < Math.min(b.length - 8, start + 65536); p++) { if ((h = synced(b, p, r))) break; }
        if (h) { read = r; break; }
      }
      if (!h) return;
      this.read = read; this.start = p; this.size = size; this.bps = (h.kbps || 0) * 125; this.duration = 0; this.toc = null;
      if (read === mpeg) {
        // The Xing (or Info) frame first: a table of contents, and the frame count.
        const side = h.kind === 3 ? (h.channels === 1 ? 17 : 32) : (h.channels === 1 ? 9 : 17), x = p + 4 + side;
        const tag = x + 8 <= b.length ? fourcc(b, x) : '';
        if (tag === 'Xing' || tag === 'Info') {
          const flags = u32(b, x + 4);
          let q = x + 8, frames = 0, bytes = 0;
          if (flags & 1) { frames = u32(b, q); q += 4; }
          if (flags & 2) { bytes = u32(b, q); q += 4; }
          if ((flags & 4) && q + 100 <= b.length) this.toc = b.slice(q, q + 100);
          this.duration = frames * h.spf / h.rate; this.bytes = bytes;
          this.start = p + h.size;
          if (this.duration > 0 && bytes > 0) this.bps = bytes / this.duration;
        } else if (p + 40 <= b.length && fourcc(b, p + 36) === 'VBRI') {
          this.start = p + h.size;
        }
        this.track = { codec: 'mp3', sampleRate: h.rate, numberOfChannels: h.channels };
      } else {
        this.track = { codec: 'mp4a.40.' + (h.profile + 1), sampleRate: h.rate, numberOfChannels: h.channels, description: h.asc };
        if (!this.bps) this.bps = h.size * h.rate / h.spf;
      }
      if (!(this.bps > 0)) this.track = null;
      this.reset(this.start);
    }
    Frames.prototype.locate = function (t) {
      let at;
      if (this.toc && this.duration > 0 && this.bytes > 0) {
        const pc = Math.min(99.999, Math.max(0, t / this.duration * 100)), i = Math.floor(pc);
        const a = this.toc[i], b = i < 99 ? this.toc[i + 1] : 256;
        at = this.start + Math.floor((a + (b - a) * (pc - i)) / 256 * this.bytes);
      } else at = this.start + Math.floor(Math.max(0, t) * this.bps);
      return at;
    };
    // `t`: the time `at` stands for. Frames are timed on from there, one after another.
    Frames.prototype.reset = function (at, t) {
      this.pending = null; this.at = at; this.sync = false;
      this.time = t !== undefined ? t : (at - this.start) / this.bps;
    };
    Frames.prototype.range = function (at) { return [at, this.size >= 0 ? Math.min(this.size, at + 131072) : at + 131072]; };
    Frames.prototype.push = function (bytes, from, emit) {
      const b = joined(this.pending, bytes);
      let p = 0;
      while (p + 8 <= b.length) {
        const h = this.sync ? this.read(b, p) : synced(b, p, this.read);
        if (!h) {
          // Lost, or not found yet: on byte by byte, as long as two frames could still follow,
          // the time moving on with the bytes skipped.
          if (!this.sync && b.length - p < 8192) break;
          this.sync = false; p++; this.time += 1 / this.bps;
          continue;
        }
        if (p + h.size > b.length) break;
        this.sync = true;
        const d = h.spf / h.rate;
        emit({ t: this.time, d, data: b.slice(p + h.head, p + h.size), track: this.track });
        this.time += d; p += h.size;
      }
      this.at += p;
      this.pending = p < b.length ? b.slice(p) : null;
    };

    // Ogg Opus: pages, their packets timed back from each page's granule position.
    function Ogg() { this.track = null; this.serial = -1; this.skip = 0; this.marks = []; this.first = 0; this.pending = null; this.at = 0; this.part = null; this.lost = true; }
    Ogg.prototype.locate = function (t) {
      let at = this.first;
      for (const m of this.marks) { if (m[0] > t) break; at = m[1]; }
      return at;
    };
    Ogg.prototype.reset = function (at) { this.pending = null; this.at = at; this.part = null; this.lost = true; };
    Ogg.prototype.range = function (at) { return [at, at + 131072]; };
    Ogg.prototype.push = function (bytes, from, emit) {
      const b = joined(this.pending, bytes);
      let p = 0;
      while (p + 27 <= b.length) {
        if (fourcc(b, p) !== 'OggS' || b[p + 4] !== 0) { this.part = null; this.lost = true; p++; continue; }
        const count = b[p + 26];
        if (p + 27 + count > b.length) break;
        let size = 27 + count;
        for (let i = 0; i < count; i++) size += b[p + 27 + i];
        if (p + size > b.length) break;
        const serial = le32(b, p + 14), lo = le32(b, p + 6), hi = le32(b, p + 10), page = this.at + p;
        let q = p + 27 + count;
        const done = [];
        // A packet carried over from a page this read did not see is dropped.
        let part = (b[p + 5] & 1) && !this.lost ? this.part : (b[p + 5] & 1) ? null : [];
        for (let i = 0; i < count; i++) {
          const n = b[p + 27 + i];
          if (part) part.push(b.subarray(q, q + n));
          q += n;
          if (n < 255) { if (part) done.push(concat(part)); part = []; }
        }
        this.part = part; this.lost = false;
        if (this.serial < 0 && done.length && done[0].length >= 19 && fourcc(done[0], 0) === 'Opus' && fourcc(done[0], 4) === 'Head') {
          this.serial = serial; this.skip = le16(done[0], 10);
          this.track = { codec: 'opus', sampleRate: 48000, numberOfChannels: done[0][9] || 2, description: done[0] };
        } else if (serial === this.serial && hi !== 0xFFFFFFFF && done.length) {
          let end = (hi * 4294967296 + lo - this.skip) / 48000;
          const timed = [];
          for (let i = done.length - 1; i >= 0; i--) {
            const d = opusDuration(done[i]);
            if (d > 0 && fourcc(done[i], 0) !== 'Opus') timed.unshift({ t: end - d, d, data: done[i], track: this.track });
            end -= d;
          }
          if (timed.length) mark(this.marks, timed[0].t, page);
          for (const f of timed) if (f.t + f.d > 0) emit(f);
        }
        p += size;
      }
      this.at += p;
      this.pending = p < b.length ? b.slice(p) : null;
    };
    function concat(parts) {
      let n = 0; for (const x of parts) n += x.length;
      const out = new Uint8Array(n); n = 0;
      for (const x of parts) { out.set(x, n); n += x.length; }
      return out;
    }

    // MP4 with sample tables: every audio sample's place in the file, and its time.
    function tables(b, s, e, into) {
      boxes(b, s, e, (t, cs, ce) => {
        if (t === 'mdia' || t === 'minf' || t === 'stbl' || t === 'edts') tables(b, cs, ce, into);
        else if (!into[t]) into[t] = [cs, ce];
      });
      return into;
    }
    function Mp4File(moov) {
      this.track = null;
      let movieScale = 1000, found = null;
      boxes(moov, 8, moov.length, (t, s, e) => {
        if (t === 'mvhd') movieScale = u32(moov, s + (moov[s] === 1 ? 20 : 12)) || 1000;
        else if (t === 'trak' && !found) {
          const into = tables(moov, s, e, {});
          if (into.hdlr && fourcc(moov, into.hdlr[0] + 8) === 'soun' && into.stsd && into.mdhd) found = into;
        }
      });
      if (!found || !found.stts || !found.stsc || !(found.stco || found.co64) || !found.stsz) return;
      const b = moov, x = found;
      const track = sampleEntry(b, x.stsd[0] + 8, x.stsd[1]);
      const scale = u32(b, x.mdhd[0] + (b[x.mdhd[0]] === 1 ? 20 : 12));
      const n = u32(b, x.stsz[0] + 8), fixed = u32(b, x.stsz[0] + 4);
      if (!track || !scale || !n || n > 4194304) return;
      const offs = new Float64Array(n), lens = new Uint32Array(n), times = new Float64Array(n + 1);
      for (let i = 0; i < n; i++) lens[i] = fixed || u32(b, x.stsz[0] + 12 + 4 * i);
      const wide = !x.stco, chunks = u32(b, (x.stco || x.co64)[0] + 4), at0 = (x.stco || x.co64)[0] + 8;
      const chunkAt = c => wide ? u64(b, at0 + 8 * c) : u32(b, at0 + 4 * c);
      const runs = u32(b, x.stsc[0] + 4);
      let k = 0;
      for (let r = 0; r < runs && k < n; r++) {
        const e = x.stsc[0] + 8 + 12 * r, first = u32(b, e) - 1, per = u32(b, e + 4);
        const last = r + 1 < runs ? u32(b, e + 12) - 1 : chunks;
        for (let c = first; c < last && c < chunks && k < n; c++) {
          let o = chunkAt(c);
          for (let j = 0; j < per && k < n; j++) { offs[k] = o; o += lens[k]; k++; }
        }
      }
      // Edit list: an empty edit delays the track; the first real one says where it starts.
      let shift = 0;
      if (x.elst) {
        const v = b[x.elst[0]], count = u32(b, x.elst[0] + 4);
        for (let i = 0, p = x.elst[0] + 8; i < count && p + 12 <= x.elst[1]; i++) {
          const length = v === 1 ? u64(b, p) : u32(b, p), empty = u32(b, p + (v === 1 ? 8 : 4)) === 0xFFFFFFFF;
          const media = v === 1 ? u64(b, p + 8) : u32(b, p + 4);
          p += v === 1 ? 20 : 12;
          if (empty) shift += length / movieScale;
          else { shift -= media / scale; break; }
        }
      }
      let dts = 0, i = 0;
      const entries = u32(b, x.stts[0] + 4);
      for (let r = 0; r < entries && i < n; r++) {
        const count = u32(b, x.stts[0] + 8 + 8 * r), delta = u32(b, x.stts[0] + 12 + 8 * r);
        for (let j = 0; j < count && i < n; j++, i++) { times[i] = dts / scale + shift; dts += delta; }
      }
      for (; i <= n; i++) times[i] = dts / scale + shift;
      this.track = track; this.n = n; this.offs = offs; this.lens = lens; this.times = times; this.i = 0;
    }
    Mp4File.prototype.sample = function (t) {
      let lo = 0, hi = this.n - 1, found = 0;
      while (lo <= hi) { const mid = (lo + hi) >> 1; if (this.times[mid] <= t) { found = mid; lo = mid + 1; } else hi = mid - 1; }
      return found;
    };
    Mp4File.prototype.locate = function (t) { return this.offs[this.sample(t)]; };
    Mp4File.prototype.reset = function (at, t) {
      let i = t !== undefined ? this.sample(t) : 0;
      if (this.offs[i] !== at) { i = 0; while (i < this.n && this.offs[i] < at) i++; }
      this.i = i;
    };
    // The next run of sound samples, across small gaps (the picture's samples between them).
    Mp4File.prototype.range = function (at) {
      if (this.i >= this.n) return [at, at];
      const from = this.offs[this.i];
      let to = from + this.lens[this.i];
      for (let j = this.i + 1; j < this.n && this.offs[j] >= to && this.offs[j] - to < 65536 && this.offs[j] + this.lens[j] - from < 1048576; j++)
        to = this.offs[j] + this.lens[j];
      return [from, to];
    };
    Mp4File.prototype.push = function (bytes, from, emit) {
      const end = from + bytes.length;
      for (; this.i < this.n && this.offs[this.i] + this.lens[this.i] <= end; this.i++) {
        const o = this.offs[this.i] - from;
        if (o < 0 || !this.lens[this.i]) continue;
        emit({ t: this.times[this.i], d: this.times[this.i + 1] - this.times[this.i], data: bytes.slice(o, o + this.lens[this.i]), track: this.track });
      }
    };

    // Fragmented MP4 and WebM files: their own stream parser, from the file's start or from
    // a mark (a fragment, a Cluster, a Cue) at or before the time asked for.
    function Streamed(parser, first) {
      this.parser = parser; this.track = parser.track; this.first = first; this.marks = parser.marks;
    }
    Streamed.prototype.locate = function (t) {
      let at = this.first;
      for (const m of this.marks) { if (m[0] > t) break; at = m[1]; }
      return at;
    };
    Streamed.prototype.reset = function (at) { this.parser.reset(at); };
    Streamed.prototype.range = function (at) { return [at, at + 262144]; };
    Streamed.prototype.push = function (bytes, from, emit) { this.parser.push(bytes, emit); this.track = this.parser.track; };

    // What the file is, from its first bytes.
    async function demuxer(reader) {
      const head = await reader.read(0, 65536);
      if (head.length < 16) return null;
      const top = fourcc(head, 4);
      if (fourcc(head, 0) === 'RIFF' && fourcc(head, 8) === 'WAVE') return new Wav(head);
      if (top === 'ftyp' || top === 'moov' || top === 'free' || top === 'wide' || top === 'skip' || top === 'mdat' || top === 'pnot') {
        // The top-level boxes, for the movie box (often at the end).
        let p = 0, b = head, base = 0;
        for (let guard = 0; guard < 64; guard++) {
          if (p - base < 0 || p - base + 16 > b.length) { b = await reader.read(p, p + 16); base = p; if (b.length < 8) return null; }
          let size = u32(b, p - base), headSize = 8;
          const type = fourcc(b, p - base + 4);
          if (size === 1) { size = u64(b, p - base + 8); headSize = 16; }
          if (size === 0 || size < headSize) return null;
          if (type === 'moov') {
            if (size > 64 * 1048576) return null;
            const moov = p - base + size <= b.length ? b.slice(p - base, p - base + size) : await reader.read(p, p + size);
            if (moov.length < size) return null;
            const file = new Mp4File(moov);
            if (file.track) return file;
            // No samples in the movie box: fragments follow it.
            const parser = new Mp4();
            parser.file = true; parser.marks = [];
            parser.push(moov, () => {});
            if (!parser.track) return null;
            parser.reset(p + size);
            return new Streamed(parser, p + size);
          }
          p += size;
        }
        return null;
      }
      if (u32(head, 0) === 0x1A45DFA3) {
        const parser = new Webm();
        parser.marks = [];
        parser.push(head, () => {});
        if (!parser.track || parser.first < 0 && parser.segment < 0) return null;
        if (parser.cuesAt >= 0 && parser.segment >= 0) {
          try {
            const at = parser.segment + parser.cuesAt, top = await reader.read(at, at + 12), id = vint(top, 0, true);
            const size = id && vint(top, id.length, false);
            if (id && id.v === 0x1C53BB6B && size && !size.unknown && size.v < 8 * 1048576) {
              const all = await reader.read(at, at + id.length + size.length + size.v);
              parser.cues(all, id.length + size.length, all.length);
            }
          } catch (e) {}
        }
        const first = parser.first >= 0 ? parser.first : parser.at;
        parser.reset(first);
        return new Streamed(parser, first);
      }
      if (fourcc(head, 0) === 'OggS') {
        const ogg = new Ogg();
        ogg.push(head, 0, () => {});
        if (!ogg.track) return null;
        ogg.first = 0;
        ogg.reset(0);
        return ogg;
      }
      // MP3 or ADTS, after any ID3v2 tag (which may run past these first bytes: album art).
      let start = 0;
      if (fourcc(head, 0).slice(0, 3) === 'ID3') start = 10 + (head[5] & 0x10 ? 10 : 0) + ((head[6] & 127) << 21 | (head[7] & 127) << 14 | (head[8] & 127) << 7 | (head[9] & 127));
      const b = start + 8192 > head.length ? await reader.read(start, start + 65536) : head, frames = new Frames(b, start + 8192 > head.length ? 0 : start, reader.size);
      if (!frames.track) return null;
      if (b !== head) { frames.start += start; frames.reset(frames.start); }
      return frames;
    }

    // One element's file: what was read of it near the playhead, in the shape the feed reads
    // MSE buffers in (`frames`, `parser`).
    const files = new WeakMap();
    function fileFor(el) {
      const src = el.currentSrc;
      if (!src || !nativeFetch || !bufferOf || !lockStream || !readStream) return null;
      let F = files.get(el);
      if (F && F.src === src) return F.failed ? null : F;
      if (F) retire(F);
      files.delete(el);
      let url;
      try { url = new URL(src, location.href); } catch (e) { return null; }
      let reader = null;
      if (url.protocol === 'blob:') {
        const blob = blobFor(el, src);
        reader = new Reader(src, 'same-origin', blob);
      } else if (url.protocol === 'data:') reader = new Reader(src, 'omit', null);
      else if (url.protocol === 'https:' || url.protocol === 'http:') {
        const same = url.origin === location.origin;
        if (refused.has(src)) return null;
        let mode = null;
        try { mode = apply(corsOf, el, []); } catch (e) {}
        reader = new Reader(src, same ? 'same-origin' : mode === 'use-credentials' ? 'include' : 'omit', null);
      } else return null;
      F = { file: true, src, reader, el: new WR(el), frames: [], bytes: 0, parser: true, demux: null, pos: 0, edge: -1,
            jump: -1, target: -1, busy: false, failed: false, dead: false, eof: false, errors: 0, retryAt: 0,
            remote: url.protocol !== 'blob:' && url.protocol !== 'data:' };
      files.set(el, F);
      return F;
    }
    // Done with: nothing more is read of it, and nothing kept.
    function retire(F) { F.dead = true; F.frames = []; F.bytes = 0; F.reader.close(); }
    // From the playhead, how far the frames already read run on without a gap: -1 if the
    // playhead itself is not covered.
    function covered(frames, now) {
      let i = search(frames, now);
      if (i < 0 || frames[i].t + frames[i].d < now - 0.05) return -1;
      let end = frames[i].t + frames[i].d;
      for (i++; i < frames.length && frames[i].t <= end + 0.05; i++) end = Math.max(end, frames[i].t + frames[i].d);
      return end;
    }
    // Keeps three seconds or more read ahead of the element, one read at a time. A read that
    // fails is tried again, half a second later and then less and less often, up to every half
    // minute: for as long as the element plays if this file has been read before, else three times.
    function fill(F, now) {
      if (F.busy || F.failed || F.dead || F.retryAt > apply(clock, performance, [])) return;
      const run = F.demux ? covered(F.frames, now) : -1;
      if (run >= now + 3 || (F.eof && run >= 0)) return;
      F.busy = true;
      (async () => {
        try {
          if (!F.demux) {
            F.demux = await demuxer(F.reader);
            if (!F.demux || !F.demux.track) { F.failed = true; return; }
          }
          const d = F.demux;
          for (let round = 0; round < 6 && !F.dead && armed; round++) {
            const el = F.el.deref();
            if (!el) return;
            const at = el.currentTime, run = covered(F.frames, at), target = Math.max(0, run < 0 ? at : run);
            if (run >= at + 3 || F.edge > at + 8) return;
            // Start over at or before the gap when the reading is past it (a seek back), or
            // when it can skip ahead to the playhead (a seek on, or fallen behind) - not to
            // read the same stretch again for a gap in the file itself.
            const jump = d.locate(target);
            if ((F.edge < 0 || F.edge > target + 0.5 || (run < 0 && jump > F.pos)) && !(jump === F.jump && target === F.target)) {
              F.pos = F.jump = jump; F.target = target;
              d.reset(jump, target);
              F.eof = false; F.edge = target;
            } else if (F.eof) return;
            const range = d.range(F.pos);
            if (!(range[1] > range[0])) { F.eof = true; return; }
            const bytes = await F.reader.read(range[0], range[1]);
            if (F.dead) return;
            if (!bytes.length) { F.eof = true; return; }
            d.push(bytes, range[0], fr => { store(F, fr, fileItem); F.edge = fr.t + fr.d; });
            F.pos = range[0] + bytes.length; F.errors = 0;
            const now = el.currentTime;
            if (F.frames.length && F.frames[0].t + F.frames[0].d < now - 10) drop(F, f => f.t + f.d < now - 10);
            if (F.bytes > 4 * 1048576) drop(F, f => f.t > now + 30 || f.t + f.d < now - 1);
          }
        } catch (e) {
          if (F.dead) return;
          if (F.reader.blocked) { refused.add(F.src); capped(refused); F.failed = true; return; }
          if (++F.errors > 2 && !(F.reader.down && known.has(F.src))) F.failed = true;
          F.retryAt = apply(clock, performance, []) + Math.min(30000, 250 * Math.pow(2, Math.min(F.errors, 8)));
        } finally { F.busy = false; }
      })();
    }
    """#
}
