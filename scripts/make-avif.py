#!/usr/bin/env python3
"""Encode AVIF copies of the screenshots that have an original PNG in media/.

Each width gets the smallest AVIF whose PSNR against the original (resized to that
width, composited on the page background) is at least the shipped WebP's, so the
switch never lowers quality. Run after adding or replacing a screenshot:
python3 scripts/make-avif.py
"""
import io, pathlib, re
import numpy as np
from PIL import Image

media = pathlib.Path(__file__).resolve().parent.parent / "media"
BG = (13, 12, 20)  # --bg behind the screenshots

def flat(im):
    im = im.convert("RGBA"); base = Image.new("RGBA", im.size, BG + (255,))
    return np.asarray(Image.alpha_composite(base, im).convert("RGB"), dtype=np.float64)

def psnr(a, b):
    return 10 * np.log10(255 ** 2 / max(np.mean((a - b) ** 2), 1e-9))

used = {m for page in media.parent.glob("*.html") for m in re.findall(r'media/([a-z0-9-]+)-\d+\.webp', page.read_text())}
for png in sorted(p for p in media.glob("*.png") if p.stem in used):
    webps = sorted(media.glob(png.stem + "-*.webp"), key=lambda p: int(p.stem.rsplit("-", 1)[1]))
    webps = [w for w in webps if w.stem.rsplit("-", 1)[1].isdigit()]
    if not webps: continue
    original = Image.open(png).convert("RGBA")
    for webp in webps:
        shipped = Image.open(webp)
        ref = flat(original.resize(shipped.size, Image.LANCZOS))
        target = psnr(flat(shipped), ref)
        lo, hi, best = 20, 95, None
        while lo <= hi:  # smallest quality that is at least as faithful
            q = (lo + hi) // 2
            buf = io.BytesIO(); original.resize(shipped.size, Image.LANCZOS).save(buf, "AVIF", quality=q, speed=6)
            if psnr(flat(Image.open(io.BytesIO(buf.getvalue()))), ref) >= target: best, hi = (q, buf.getvalue()), q - 1
            else: lo = q + 1
        out = webp.with_suffix(".avif")
        if best and len(best[1]) < webp.stat().st_size:
            out.write_bytes(best[1])
            print(f"{out.name}: {len(best[1])//1024} KB (webp {webp.stat().st_size//1024} KB, q{best[0]}, {target:.1f} dB)")
        else:
            out.unlink(missing_ok=True); print(f"{webp.name}: AVIF not smaller at equal quality, kept WebP only")
            for page in media.parent.glob("*.html"):
                if f"media/{out.name}" in page.read_text():
                    print(f"  WARNING: {page.name} still lists media/{out.name}; remove its <source> or the picture breaks")
