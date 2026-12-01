#!/usr/bin/env python3
"""Write tiny blurred previews of the site's lazy screenshots into site.css.

Each lazy <img> shows its preview (matched by file name) while the real picture
downloads, so something is on screen at once and nothing paints in chunks.
Run after adding or replacing a screenshot: python3 scripts/make-placeholders.py
"""
import base64, io, pathlib, re
from PIL import Image, ImageFilter

root = pathlib.Path(__file__).resolve().parent.parent
names = set()
for page in root.glob("*.html"):
    for tag in re.findall(r'<img [^>]*loading="lazy"[^>]*>', page.read_text()):
        src = re.search(r'src="(media/[^"]+)-\d+\.webp"', tag)
        if src: names.add(src.group(1))

rules = []
for name in sorted(names):
    smallest = min(root.glob(name + "-*.webp"), key=lambda p: p.stat().st_size)
    img = Image.open(smallest).convert("RGBA")
    img.thumbnail((32, 32 * img.height // img.width))
    img = img.filter(ImageFilter.GaussianBlur(0.6))
    out = io.BytesIO(); img.save(out, "WEBP", quality=50)
    data = base64.b64encode(out.getvalue()).decode()
    rules.append(f'img.pending[src^="{name}-"] {{ background-image: url(data:image/webp;base64,{data}); }}')

css = root / "site.css"
start, end = "/* placeholders:start (scripts/make-placeholders.py) */", "/* placeholders:end */"
text = css.read_text()
block = start + "\n" + "\n".join(rules) + "\n" + end
text = re.sub(re.escape(start) + r".*?" + re.escape(end), lambda _: block, text, flags=re.S) if start in text else text.rstrip() + "\n" + block + "\n"
css.write_text(text)
print(f"{len(rules)} placeholders, {len(block)} bytes")
