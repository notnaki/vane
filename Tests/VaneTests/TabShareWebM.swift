/// A minimal WebM (Matroska) muxer in page script, for tab-share fixtures: an Opus track and
/// one Cluster, both of unknown size, as a live MSE player appends them. Nothing binary is
/// checked in; the WebKit fixture encodes its Opus with WebCodecs and muxes it here.
enum TabShareWebM {
    /// `vaneWebM(opusHead, packets, lacedFrom)`: packets are `{ t: microseconds, data }`;
    /// from index `lacedFrom` on they go two to a SimpleBlock with Xiph lacing.
    static let muxer = """
        function vaneWebM(head, packets, lacedFrom) {
          const out = [];
          const put = bytes => { for (const b of bytes) out.push(b); };
          const id = n => { const b = []; while (n > 0) { b.unshift(n & 255); n = Math.floor(n / 256); } return b; };
          const size = n => { const b = [0x01]; for (let i = 6; i >= 0; i--) b.push(Math.floor(n / Math.pow(2, 8 * i)) & 255); return b; };
          const el = (i, payload) => [...id(i), ...size(payload.length), ...payload];
          const uint = v => { const b = []; do { b.unshift(v & 255); v = Math.floor(v / 256); } while (v > 0); return b; };
          const text = s => Array.from(s, c => c.charCodeAt(0));
          const f64 = v => Array.from(new Uint8Array(new Float64Array([v]).buffer)).reverse();
          put(el(0x1A45DFA3, [...el(0x4286, [1]), ...el(0x42F7, [1]), ...el(0x42F2, [4]), ...el(0x42F3, [8]),
                              ...el(0x4282, text('webm')), ...el(0x4287, [4]), ...el(0x4285, [2])]));
          put([0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]);
          put(el(0x1549A966, [...el(0x2AD7B1, uint(1000000)), ...el(0x4D80, text('vane')), ...el(0x5741, text('vane'))]));
          put(el(0x1654AE6B, el(0xAE, [...el(0xD7, [1]), ...el(0x73C5, [1]), ...el(0x83, [2]), ...el(0x86, text('A_OPUS')),
                                       ...el(0x63A2, Array.from(head)), ...el(0xE1, [...el(0xB5, f64(48000)), ...el(0x9F, [2])])])));
          put([0x1F, 0x43, 0xB6, 0x75, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]);
          put(el(0xE7, [0]));
          for (let i = 0; i < packets.length;) {
            const p = packets[i], rel = Math.round(p.t / 1000);
            if (i >= lacedFrom && i + 1 < packets.length) {
              const a = Array.from(p.data), b = Array.from(packets[i + 1].data), lace = [];
              let n = a.length; while (n >= 255) { lace.push(255); n -= 255; } lace.push(n);
              put(el(0xA3, [0x81, (rel >> 8) & 255, rel & 255, 0x82, 1, ...lace, ...a, ...b]));
              i += 2;
            } else {
              put(el(0xA3, [0x81, (rel >> 8) & 255, rel & 255, 0x80, ...Array.from(p.data)]));
              i += 1;
            }
          }
          return new Uint8Array(out);
        }
        """

    /// `vaneOgg(opusHead, packets, segments)`: an Ogg Opus file of 20 ms packets, at most
    /// `segments` lacing values to a page, so a packet over 255 bytes may run on to the next
    /// page; real CRCs.
    static let ogg = """
        function vaneOgg(head, packets, segments) {
          const table = []; for (let i = 0; i < 256; i++) { let c = i << 24; for (let k = 0; k < 8; k++) c = c & 0x80000000 ? (c << 1) ^ 0x04C11DB7 : c << 1; table.push(c >>> 0); }
          const out = []; let seq = 0;
          const le = (v, n) => { const b = []; for (let i = 0; i < n; i++) { b.push(v % 256); v = Math.floor(v / 256); } return b; };
          const page = (lacing, body, type, granule) => {
            const g = granule < 0 ? [255, 255, 255, 255, 255, 255, 255, 255] : le(granule, 8);
            const bytes = [79, 103, 103, 83, 0, type, ...g, 1, 0, 0, 0, ...le(seq++, 4), 0, 0, 0, 0, lacing.length, ...lacing, ...body];
            let crc = 0; for (const b of bytes) crc = ((crc << 8) ^ table[((crc >>> 24) ^ b) & 255]) >>> 0;
            bytes.splice(22, 4, ...le(crc, 4));
            for (const b of bytes) out.push(b);
          };
          const lace = n => { const l = []; while (n >= 255) { l.push(255); n -= 255; } l.push(n); return l; };
          page(lace(head.length), Array.from(head), 2, 0);
          const tags = [79, 112, 117, 115, 84, 97, 103, 115, 0, 0, 0, 0, 0, 0, 0, 0];
          page(lace(tags.length), tags, 0, 0);
          // Every packet's segments in a row, then cut into pages.
          const parts = [];
          let granule = head[10] | (head[11] << 8);
          for (const p of packets) {
            const data = Array.from(p.data), l = lace(data.length);
            granule += 960;
            l.forEach((n, k) => parts.push({ n, bytes: data.slice(k * 255, k * 255 + n), end: k === l.length - 1 ? granule : -1 }));
          }
          let continued = false;
          for (let i = 0; i < parts.length; i += segments) {
            const group = parts.slice(i, i + segments);
            let end = -1; for (const g of group) if (g.end >= 0) end = g.end;
            const last = i + segments >= parts.length;
            page(group.map(g => g.n), [].concat(...group.map(g => g.bytes)), (continued ? 1 : 0) | (last ? 4 : 0), end);
            continued = group[group.length - 1].n === 255;
          }
          return new Uint8Array(out);
        }
        """
}
