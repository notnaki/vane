# Documentation

- **Ship docs with the change.** Any PR that changes what a user sees or does updates the matching guide (`docs/BROWSING.md`, `FEATURES.md`, `DATA-AND-PRIVACY.md`, `INTEGRATIONS.md`, or `README.md`) in the same PR. Removed or renamed settings, menus, and shortcuts are fixed everywhere they appear (`grep -rn` the old name across `docs/` and `README.md`).
- **Show, don't only tell.** Prefer a picture over a paragraph:
  - A Mermaid diagram (` ```mermaid `, which GitHub renders) for anything with structure or flow: what belongs to what, what happens when, which route data takes.
  - A table for options, states, shortcuts, and comparisons.
  - A screenshot for a new or changed screen, and a side-by-side table when a setting switches between modes (Default/Streamlined, toolbar, window border, Light/Dark). Store them in `docs/images/` as WebP, about 1600 px wide and under 200 KB (`cwebp -q 82`), with alt text; or reuse the website's (`https://vane.so/media/…-1536.webp`). Put the same image in `media/guide/` on the `website` branch and use it in `docs.html` when it shows a feature there, following the media rules in [RELEASING.md](../RELEASING.md) (`width`/`height`, `alt`, `loading="lazy"`, and a `site.css?v=` bump when CSS changes).
  - Capture only a window of an isolated demo copy (own bundle id, throwaway `VANE_DATA_DIR`, public pages, no accounts) with `screencapture -x -o -l<window-id>`, never the user's screen or their running Vane, and only when the user has allowed window launches that round. Otherwise leave a `<!-- screenshot: … -->` note and list the shots needed in the PR.
- **Keep diagrams small and true.** Five to eight nodes, labels in the guide's own words, and only behaviour the code has today. Update or delete a diagram in the same PR that makes it wrong.
- Settings paths use **bold** with arrows (**Settings → Max → …**) and match the app's labels exactly.
