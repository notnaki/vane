#!/usr/bin/env python3
"""Project rules, enforced. Run by .githooks (commit, push) and by CI's required `checks`.

    scripts/check-rules.py --staged       what is about to be committed
    scripts/check-rules.py --base REF     everything between REF and HEAD, as CI does

Each rule states what is not allowed, why, and the fix. Rules read either the whole tree
(nothing may break them) or only the lines a change adds (older code may still).
Rules no check can judge are listed in docs/agents/enforcement.md.
"""
import argparse
import collections
import os
import pathlib
import re
import subprocess
import sys
import tempfile

# rule: (why it exists, how to fix it, where it is written down)
RULES = {
    "module-import": ("A module may only use the layers below it, and only what Package.swift declares.",
                      "Move the code to a module that may import it, or have `vane` declare a hook the feature fills.",
                      "docs/agents/modules.md#layers"),
    "module-layers": ("Imports only go downwards: VaneCore, then vane, then features, then VaneApp.",
                      "Remove the dependency; where a lower layer needs a higher one, use a hook.",
                      "docs/agents/modules.md#layers"),
    "vane-cross-module": ("-cross-module-optimization recompiles vane's per-frame code differently and slows animations.",
                          "Remove swiftSettings from the `vane` target.",
                          "docs/agents/modules.md#performance-rule-per-frame-code-stays-in-vane"),
    "access-package": ("Only VaneCore is public (iOS compiles it too). Elsewhere `public` blocks the optimizer for nothing.",
                       "Write `package` if another module uses it, otherwise no modifier.",
                       "docs/agents/modules.md#access"),
    "package-final": ("The optimizer must assume another module subclasses a non-final package class, and stops devirtualizing calls.",
                      "Write `package final class`.",
                      "docs/agents/modules.md#access"),
    "feature-install": ("A feature whose install() is never called leaves its hooks on their empty defaults, silently.",
                        "Call it in installFeatures() in Sources/VaneApp/Features.swift.",
                        "docs/agents/modules.md#when-vane-needs-a-feature"),
    "hook-location": ("Hooks other modules fill live together, so what `vane` expects from features can be found.",
                      "Declare it in Sources/Vane/<Feature>Hooks.swift.",
                      "docs/agents/modules.md#when-vane-needs-a-feature"),
    "per-frame": ("Code that runs every frame must live in `vane`; calls across modules are not inlined.",
                  "Move the per-frame code, and what it calls, into Sources/Vane.",
                  "docs/agents/modules.md#performance-rule-per-frame-code-stays-in-vane"),
    "motion": ("Animations must stop for Reduce Motion and Battery Saver.",
               "Use Motion.animate(…) { … }, or pass `Motion.reduced ? nil : …` as the animation.",
               "docs/agents/ui-motion.md"),
    "motion-ios": ("The iPhone root's Reduce Motion filter doesn't reach a sheet, a cover or a pushed screen: it keeps animating.",
                   "Put `.motionPolicy()` on the view it shows.",
                   "docs/agents/ui-motion.md"),
    "test-sleep": ("A fixed sleep guesses when something is ready: too short on a busy runner, wasted time elsewhere.",
                   "Poll the condition in a bounded loop. If the delay itself is what is tested, say why on the "
                   "same line: `// delay: <reason>`.",
                   "docs/agents/native-fixtures.md"),
    "blanket-kill": ("This also quits the user's own Vane and other tasks' copies.",
                     "Signal the exact PID you launched.",
                     "docs/agents/test-apps.md"),
    "release-cache": ("Release builds contain the OAuth secret, and pull requests can read Actions caches.",
                      "Remove the cache step from the release workflow.",
                      "docs/RELEASING.md#local-signing"),
    "doc-image": ("Guide images are WebP, about 1600 px wide and under 200 KB, so pages load quickly.",
                  "Convert it: cwebp -q 82 -resize 1600 0 in.png -o out.webp",
                  "docs/agents/docs.md"),
    "doc-alt": ("Screen readers need a description of every image.",
                "Add alt text that says what the picture shows.",
                "docs/agents/docs.md"),
    "doc-diagram": ("Diagrams stay small enough to read: at most eight nodes.",
                    "Drop detail or split the diagram.",
                    "docs/agents/docs.md"),
    "doc-link": ("The link leads nowhere.",
                 "Point it at a file or heading that exists.",
                 "CONTRIBUTING.md#test-it"),
    "doc-label": ("Paths in the guides must match the app's labels exactly, or readers can't find them.",
                  "Use the label as the app's source spells it.",
                  "docs/agents/docs.md"),
    "doc-stale": ("This change removes a label from the app that a guide still names.",
                  "Update the guide in the same change.",
                  "docs/agents/docs.md"),
    "doc-new-setting": ("A new setting ships with its documentation.",
                        "Describe it, by its exact label, in the matching guide in docs/ or in README.md.",
                        "docs/agents/docs.md"),
    "rules-alone": ("A change that loosens a rule must not hide inside the change that breaks it.",
                    "Put the rule change in its own pull request, or make the code follow the rule.",
                    "docs/agents/enforcement.md"),
}

# Reviewed exceptions, (rule, path). Adding one is a rule change: see rules-alone.
EXCEPTIONS = {
    ("per-frame", "Sources/VaneMedia/TabShareCapture.swift"),  # paces a video capture, not the interface
}
ENFORCEMENT = re.compile(r"(scripts/(check-rules|check-modules|test-check-rules|agent-guard)\.py|\.githooks/.*|\.claude/.*)")
GUIDES = re.compile(r"(README|docs/[A-Z][A-Z_-]*)\.md")
ATTRIBUTES = r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*"
MODIFIERS = r"^[ \t]*(?:@?\w+(?:\([^)\n]*\))?[ \t]+)*?"  # attributes too, in any order
DECLARATION = r"(?:\w+(?:\(\w+\))?[ \t]+)*(?:class|struct|enum|actor|protocol|extension|func|var|let|init|typealias|subscript)\b"
LITERAL = re.compile(r'"((?:[^"\\]|\\.)*)"')


def code_only(text):
    """Swift with comments and string contents blanked, so every offset stays the same."""
    return re.sub(r'(#+)("""|")[\s\S]*?\2\1|"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*[\s\S]*?\*/',
                  lambda m: re.sub(r"[^\n]", " ", m[0]), text)


def enclosing(code, position):
    """The start and header of each block around `position`, innermost first, out to its function."""
    depth = 0
    for i in range(position - 1, -1, -1):
        if code[i] == "}":
            depth += 1
        elif code[i] == "{" and depth:
            depth -= 1
        elif code[i] == "{":
            start = statement(code, i)
            header = code[start:i]
            while header != (header := re.sub(r"\{[^{}]*\}", " ", header)):
                pass  # closures inside the header are not the header
            yield start, header
            if re.search(r"\b(?:func|init|var|deinit|subscript)\b", header):
                return


def call(code, start):
    """A call's arguments and first trailing closure (and its `content:`), from just after its name."""
    depth = 0
    for i in range(start, len(code)):
        depth += {"(": 1, "{": 1, ")": -1, "}": -1}.get(code[i], 0)
        if not depth and (code[i] == "}" and not re.match(r"\s*content\s*:\s*\{", code[i + 1:i + 200])
                          or code[i] == ")" and not re.match(r"\s*\{", code[i + 1:i + 200])):
            return code[start:i + 1]
    return code[start:]


def statement(code, end):
    """Where the statement before `end` starts; it may span lines and hold closures of its own."""
    depth = 0
    for i in range(end - 1, -1, -1):
        c = code[i]
        if c in ")]}":
            depth += 1
        elif c in "([{":
            if not depth:
                return i + 1
            depth -= 1
        elif not depth and (c == ";" or c == "\n"
                            and not re.search(r"(?:[,&|+\-*/=<:.]|\s[?>])\s*$", code[max(0, i - 200):i])
                            and not re.match(r"\s*(?:[&|?:.,+*/={-]|(?:async|throws|rethrows|where|else)\b)", code[i:i + 200])):
            return i + 1
    return 0


def git(*args, **options):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True, errors="replace", **options).stdout


class Check:
    def __init__(self, base, head, whole_change):
        self.whole_change = whole_change
        self.problems = []
        self.paths = set(git("ls-tree", "-r", "--name-only", "-z", "--full-tree", head).split("\0")) - {""}
        self.folders = {str(p) for path in self.paths for p in pathlib.PurePosixPath(path).parents}
        self.temporary = tempfile.TemporaryDirectory(prefix="vane-rules-")
        self.root = pathlib.Path(self.temporary.name)
        archive = subprocess.Popen(["git", "archive", "--format=tar", head],
                                   stdout=subprocess.PIPE, cwd=git("rev-parse", "--show-toplevel").strip())
        subprocess.run(["tar", "-xf", "-", "-C", self.root], stdin=archive.stdout, check=True)
        if archive.wait():
            sys.exit("check-rules: could not read the tree to check")
        self.swift = {p: self.read(p) for p in sorted(self.paths) if p.startswith("Sources/") and p.endswith(".swift")}
        self.docs = {p: self.read(p) for p in sorted(self.paths)
                     if p.endswith(".md") and not p.startswith(("docs/superpowers/", ".github/"))}
        self.literals = {m for text in self.swift.values() for m in LITERAL.findall(text)}
        self.literals |= {m for p in self.paths if p.startswith("iOS/") and p.endswith(".swift") for m in LITERAL.findall(self.read(p))}
        self.source = "\n".join(self.swift.values())
        self.changed = [p for p in git("diff", "--name-only", "--no-renames", "-z", base, head, "--").split("\0") if p]
        self.added, self.removed = self.diff(base, head)
        if not whole_change and subprocess.run(["git", "rev-parse", "-q", "--verify", "MERGE_HEAD"], capture_output=True).returncode == 0:
            # Concluding a merge stages the other branch's changes, which are not this one's.
            self.changed, self.added, self.removed = [], [], []

    def read(self, path):
        return (self.root / path).read_text(errors="replace")

    @staticmethod
    def diff(base, head):
        """Changed lines as (path, line number, text). A moved file's lines count only where they changed."""
        added, removed, path, line = [], [], None, 0
        text = git("-c", "core.quotePath=false", "diff", "-U0", "-M", "--no-color", "--no-ext-diff",
                   "--src-prefix=a/", "--dst-prefix=b/", base, head, "--")
        header = True
        for row in text.split("\n"):
            if row.startswith("diff --git "):
                header = True
            elif row.startswith("@@"):
                header, line = False, int(re.search(r"\+(\d+)", row)[1])
            elif header and row.startswith(("--- a/", "+++ b/")):
                path = row[6:].rstrip("\t")
            elif not header and row.startswith("+"):
                added.append((path, line, row[1:]))
                line += 1
            elif not header and row.startswith("-"):
                removed.append((path, line, row[1:]))
        return added, removed

    def fail(self, rule, path, line, what):
        if (rule, path) not in EXCEPTIONS:
            self.problems.append((path, line, rule, what))

    def matches(self, rx, files):
        """Lines of `files` matching `rx`, comments left out."""
        for path, text in files.items():
            for m in re.finditer(rx, text, re.M):
                start = text.rfind("\n", 0, m.end()) + 1
                if not text[start:m.end()].lstrip().startswith(("//", "*", "/*")):
                    yield path, text.count("\n", 0, m.end()) + 1, m

    # Modules

    def modules(self):
        package = self.read("Package.swift")
        targets = {}
        chunks = re.split(r"\.(?=(?:executableTarget|target|testTarget)\()", package)[1:]
        for chunk in chunks:
            name = re.search(r'name:\s*"(\w+)"', chunk)[1]
            dependencies = re.search(r"dependencies:\s*\[([^\]]*)\]", chunk)
            targets[name] = set(LITERAL.findall(dependencies[1])) if dependencies else set()
            line = package[:package.index(chunk)].count("\n") + 1
            if name == "vane" and re.search(r"swiftSettings|unsafeFlags", chunk):
                self.fail("vane-cross-module", "Package.swift", line, "The `vane` target has swiftSettings.")
            allowed = {"VaneCore": set(), "vane": {"VaneCore", "ExtensionResourceBridge"}}.get(name)
            above = targets[name] - allowed if allowed is not None else targets[name] & {"VaneApp"}
            if above and "testTarget(" not in chunk[:12]:
                self.fail("module-layers", "Package.swift", line, f"{name} depends on {', '.join(sorted(above))}.")
        rx = ATTRIBUTES + r"(?:(?:public|package|internal|private|fileprivate)\s+)?import\s+(?:(?:class|struct|enum|protocol|func|var|let|typealias)\s+)?(\w+)"
        for path, line, m in self.matches(rx, self.swift):
            module = path.split("/")[1].replace("Vane", "vane") if path.startswith("Sources/Vane/") else path.split("/")[1]
            if m[1] in targets and module in targets and m[1] not in targets[module]:
                self.fail("module-import", path, line, f"{module} imports {m[1]}, which Package.swift does not list for it.")

    def access(self):
        closed = {p: t for p, t in self.swift.items() if not p.startswith(("Sources/VaneCore/", "Sources/VaneApp/"))}
        for path, line, m in self.matches(MODIFIERS + r"(public|open)[ \t]+" + DECLARATION, closed):
            self.fail("access-package", path, line, f"`{m[1]}` outside VaneCore.")
        for path, line, m in self.matches(MODIFIERS + r"package[ \t]+(?:\w+[ \t]+)*?class[ \t]+(?!func\b|var\b)(\w+)", closed):
            if not re.search(r"\bfinal\b", m[0]) and not re.search(rf"\bclass\s+\w+\s*(?:<[^>]*>)?\s*:\s*(?:\w+\.)?{m[1]}\b", self.source):
                self.fail("package-final", path, line, f"`package class {m[1]}` has no subclass and is not final.")

    def features(self):
        # A feature's own installer may call others in its module, so any call counts.
        installed = {m[1] for _, _, m in self.matches(r"(\w+)\.install\(\)", self.swift)}
        features = {p: t for p, t in self.swift.items() if not p.startswith(("Sources/Vane/", "Sources/VaneApp/"))}
        for path, line, m in self.matches(ATTRIBUTES + r"package\s+static\s+func\s+install\(\)", features):
            owner = re.findall(r"\b(?:enum|struct|class|actor|extension)\s+([A-Z]\w*)", features[path][:m.end()])
            if owner and owner[-1] not in installed:
                self.fail("feature-install", path, line, f"{owner[-1]}.install() is never called.")
        for path, line, text in self.added:
            if (path.startswith("Sources/Vane/") and not path.endswith("Hooks.swift")
                    and re.match(MODIFIERS + r"var\s+\w+\s*:\s*\(*(?:@\w+\s+)*\(.*->", text)
                    and {"package", "static"} <= set(text.split("var")[0].split())):
                self.fail("hook-location", path, line, "A hook closure outside a …Hooks.swift file.")

    def interface(self):
        for path, line, m in self.matches(r"\b(CADisplayLink|CVDisplayLink\w*|TimelineView)\b",
                                          {p: t for p, t in self.swift.items() if not p.startswith("Sources/Vane/")}):
            self.fail("per-frame", path, line, f"{m[1]} outside `vane`.")
        for path, line, text in self.added:
            if not path.startswith("Sources/") or not path.endswith(".swift") or path == "Sources/Vane/Motion.swift":
                continue
            for code, position in self.calls(path, line, text, r"\bwithAnimation\b"):
                blocks = list(enclosing(code, position))
                start = blocks[-1][0] if blocks else position
                end = position + len("withAnimation")
                if code[end:end + 1] == "(":
                    depth = 0
                    for end in range(end, len(code)):
                        depth += {"(": 1, ")": -1}.get(code[end], 0)
                        if not depth:
                            break
                # The check may come earlier in the function: a guard, or the animation's own `let`.
                if not re.search(r"Motion\.|\b\w*[rR]educe(?:d|Motion|dMotion)\b|\bmotion\(", code[start:end]):
                    self.fail("motion", path, line, "withAnimation without a Reduce Motion check.")
        # ponytail: one policy anywhere in the block is enough, so one inside another's block can cover for it.
        for path in self.paths:
            if not path.startswith("iOS/Vane/") or not path.endswith(".swift"):
                continue
            code = code_only(self.read(path))
            for m in re.finditer(r"(?<!case )\.(?:sheet|fullScreenCover|popover|navigationDestination)(?=\()|\bUIHostingController(?=\()|\bNavigationLink(?=\s*[({])", code):
                shown = call(code, m.end())
                # A link with a value shows what a navigationDestination declares.
                elsewhere = m[0] == "NavigationLink" and re.match(r"\s*\((?:[^(){}]|\([^()]*\))*\bvalue:", shown)
                if not elsewhere and not re.search(r"\.motionPolicy\(\)", shown):
                    self.fail("motion-ios", path, code.count("\n", 0, m.start()) + 1, f"{m[0]} without .motionPolicy().")

    def calls(self, path, line, text, rx):
        """Where `rx` occurs in the code of an added line, as (the file's code, offset)."""
        if not re.search(rx, text):
            return
        code = code_only(self.read(path))
        start = sum(len(l) + 1 for l in code.split("\n")[:line - 1])
        for m in re.finditer(rx, code[start:start + len(text)]):
            yield code, start + m.start()

    # Tests, scripts, workflows

    def tests(self):
        for path, line, text in self.added:
            if not path.startswith(("Tests/", "iOS/Tests/")) or not path.endswith(".swift"):
                continue
            if re.search(r"//\s*delay:\s*\w+", text):
                continue
            for code, position in self.calls(path, line, text, r"\b(?:Task(?:<[^>]*>)?|Thread)\.sleep\(|(?<!\.)\bu?sleep\(|\bRunLoop\.\w+\.run\(until"):
                if not any(re.search(r"\b(?:while|for|repeat)\b", header) for _, header in enclosing(code, position)):
                    self.fail("test-sleep", path, line, "A fixed sleep in a test.")

    def scripts(self):
        files = {p: self.read(p) for p in self.paths
                 if re.search(r"\.(sh|py|yml|swift)$", p) and not ENFORCEMENT.fullmatch(p)}
        for path, line, m in self.matches(r"\b(?:killall|pkill)\b[^\n]*\b[Vv]ane\b|\bkill\b[^\n]*\bpgrep\b[^\n]*\b[Vv]ane\b|\bpgrep\b[^\n]*\b[Vv]ane\b[^\n]*\bkill\b|\bquit app[^\n]*\bVane\b", files):
            self.fail("blanket-kill", path, line, f"`{m[0].strip()}`")
        for path, line, m in self.matches(r"actions/cache\S*", {k: v for k, v in files.items() if k.endswith("/release.yml")}):
            self.fail("release-cache", path, line, f"`{m[0]}` in the release workflow.")

    # Documentation

    def documentation(self):
        for path in sorted(p for p in self.paths if p.startswith("docs/images/")):
            data = (self.root / path).read_bytes()
            if data[8:12] != b"WEBP":
                self.fail("doc-image", path, 1, "Not a WebP file.")
            elif len(data) > 200 * 1024 or webp_width(data) > 1700:
                self.fail("doc-image", path, 1, f"{len(data) // 1024} KB, {webp_width(data)} px wide.")
        for path, text in self.docs.items():
            plain = re.sub(r"```.*?```|`[^`\n]*`", lambda m: re.sub(r"[^\n]", " ", m[0]), text, flags=re.S)
            where = lambda m: (path, plain.count("\n", 0, m.start()) + 1)
            for m in re.finditer(r"!\[\s*\]\(|<img\b(?![^>]*\balt=\"[^\"]+\")[^>]*>", plain):
                self.fail("doc-alt", *where(m), f"No alt text: {m[0][:80]}")
            for m in re.finditer(r"\]\(<?([^)\s>]+)[^)]*\)|(?:src|href)=\"([^\"]+)\"|^ {0,3}\[[^\]^][^\]]*\]:\s*<?([^\s>]+)", plain, re.M):
                target = m[1] or m[2] or m[3]
                if not re.match(r"[a-z]+:|//", target) and not self.resolves(path, target):
                    self.fail("doc-link", *where(m), f"{target} does not exist.")
            if GUIDES.fullmatch(path):
                for m in re.finditer(r"```mermaid\n(.*?)```", text, re.S):
                    rows = re.sub(r'"[^"]*"|\|[^|\n]*\||\[[^\]\n]*\]|\([^)\n]*\)|\{[^}\n]*\}', " ", m[1]).strip().split("\n")
                    nodes = {n for row in rows[1:] for n in re.findall(r"(?<![\w:])[A-Za-z]\w*", re.sub(r"--\s+[^->\n]+\s+--", "--", row))
                             if not re.match(r"\s*(?:subgraph|end|direction|style|linkStyle|class|classDef|click|%%)\b", row)}
                    if re.match(r"flowchart|graph", rows[0]) and len(nodes) > 8:
                        self.fail("doc-diagram", *where(m), f"A diagram with {len(nodes)} nodes.")
                for m in re.finditer(r"\*\*([^*\n]+(?:→[^*\n]+)+)\*\*", plain):
                    for label in map(str.strip, m[1].split("→")):
                        if label and label not in self.literals and label not in PLACES:
                            self.fail("doc-label", *where(m), f"The app has no label “{label}”.")

    def resolves(self, path, target):
        file, _, anchor = target.partition("#")
        file = os.path.normpath(os.path.join("" if file[0] == "/" else os.path.dirname(path), file.lstrip("/"))) if file else path
        if file not in self.paths:
            return file in self.folders
        if not anchor or file not in self.docs:
            return True
        slugs = collections.Counter()
        text = re.sub(r"```.*?```", "", self.docs[file], flags=re.S)
        found = set(re.findall(r"(?:id|name)=\"([^\"]+)\"", text))
        for heading in re.findall(r"^#{1,6}\s+(.+?)\s*#*$", text, re.M):
            heading = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", heading)
            slug = re.sub(r"[^\w\- ]", "", heading.lower()).replace(" ", "-")
            found.add(f"{slug}-{slugs[slug]}" if slugs[slug] else slug)
            slugs[slug] += 1
        return anchor in found

    def labels(self):
        guides = {p: t for p, t in self.docs.items() if GUIDES.fullmatch(p)}
        gone = {label for path, _, text in self.removed if path.startswith("Sources/") and path.endswith(".swift")
                for label in LITERAL.findall(text) if len(label) > 3 and label[0].isupper()}
        # A label may be one part of a longer literal: " · Press Esc to exit".
        gone -= {part.strip() for kept in self.literals for part in re.split(r"\\\([^)]*\)|[·—▸:\n]", kept)}
        for path, text in guides.items():
            for m in re.finditer(r"\*\*([^*\n→]+)\*\*", text):  # doc-label covers paths with arrows
                if m[1].strip() in gone:
                    self.fail("doc-stale", path, text.count("\n", 0, m.start()) + 1, f"“{m[1]}” is no longer in the app.")
        if not self.whole_change:
            return  # The guide may come in a later commit; pushing and CI check the whole change.
        row = re.compile(r'\b(?:SettingsRow\(|DataRow\([^")]*(?:"[^"]*"[^")]*)?title:)\s*"((?:[^"\\]|\\.)*)"')
        before = {label for _, _, text in self.removed for label in LITERAL.findall(text)}
        added = {(path, line) for path, line, _ in self.added}
        named = {part.strip() for guide in guides.values() for bold in re.findall(r"\*\*([^*\n]+)\*\*", guide) for part in bold.split("→")}
        everything = "\n".join(guides.values())
        for path in sorted({p for p, _ in added} & set(self.swift)):
            for m in row.finditer(self.swift[path]):
                label, line = m[1], self.swift[path].count("\n", 0, m.end()) + 1
                # One word is too common to look for in running text, so it must be in bold.
                known = label in named or " " in label and re.search(rf"(?<!\w){re.escape(label)}(?!\w)", everything)
                if (path, line) in added and label not in before and "\\(" not in label and not known:
                    self.fail("doc-new-setting", path, line, f"The setting “{label}” is in no guide.")

    def rules_alone(self):
        rules = [p for p in self.changed if ENFORCEMENT.fullmatch(p)]
        product = [p for p in self.changed if p.startswith(("Sources/", "Tests/", "iOS/"))]
        if rules and product:
            self.fail("rules-alone", rules[0], 1, f"Changed together with app code ({product[0]}).")

    def run(self):
        for check in (self.modules, self.access, self.features, self.interface, self.tests,
                      self.scripts, self.documentation, self.labels, self.rules_alone):
            check()
        budgets = subprocess.run([sys.executable, self.root / "scripts/check-modules.py"], capture_output=True, text=True)
        actions = os.environ.get("GITHUB_ACTIONS") == "true"
        for path, line, rule, what in sorted(set(self.problems)):
            why, fix, doc = RULES[rule]
            print(f"{path}:{line}: [{rule}] {what}\n    Why: {why}\n    Fix: {fix}\n    Rule: {doc}\n")
            if actions:
                print(f"::error file={path},line={line},title={rule}::{what} {why} Fix: {fix}")
        if budgets.returncode:
            print("".join(l + "\n" for l in budgets.stdout.splitlines() if "::error::" in l) or budgets.stderr)
        self.temporary.cleanup()
        count = len(set(self.problems)) + (budgets.returncode != 0)
        print(f"Project rules: {count or 'no'} problem{'' if count == 1 else 's'}.")
        return 1 if count else 0


# Path parts that are not text in Vane's source.
PLACES = {"⋯",  # an icon-only button
          "AutoFill", "Passwords…",  # macOS adds Edit → AutoFill itself
          "Export Data"}  # Arc's own setting, in the import guide


def webp_width(data):
    kind = data[12:16]
    if kind == b"VP8X":
        return int.from_bytes(data[24:27], "little") + 1
    if kind == b"VP8L":
        return (int.from_bytes(data[21:23], "little") & 0x3FFF) + 1
    return int.from_bytes(data[26:28], "little") & 0x3FFF


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--staged", action="store_true")
    source.add_argument("--base")
    parser.add_argument("--head", default="HEAD")
    args = parser.parse_args()
    if args.staged:
        return Check("HEAD", git("write-tree").strip(), whole_change=False).run()
    return Check(args.base, args.head, whole_change=True).run()


if __name__ == "__main__":
    sys.exit(main())
