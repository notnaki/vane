#!/usr/bin/env python3
"""Every rule fails on code that breaks it and passes on code that doesn't; the hooks and guard block."""
import concurrent.futures
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

SCRIPTS = pathlib.Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
sys.dont_write_bytecode = True

GOOD = {
    "Package.swift": '''let package = Package(targets: [
    .executableTarget(name: "VaneApp", dependencies: ["vane", "VaneCore", "VaneAI"], path: "Sources/VaneApp"),
    .target(name: "vane", dependencies: ["VaneCore"], path: "Sources/Vane"),
    .target(name: "VaneCore", swiftSettings: library),
    .target(name: "VaneAI", dependencies: ["vane"]),
])
''',
    "Sources/VaneApp/Features.swift": "import vane\nimport VaneAI\npublic func installFeatures() {\n    AIHooks.install()\n}\n",
    "Sources/VaneCore/Core.swift": "import Foundation\npublic struct Core {}\n",
    "Sources/Vane/Tabs.swift": 'import VaneCore\npackage final class Tabs {}\npackage class Base {}\nfinal class Sub: Base {}\nlet a = "Appearance"\nlet b = "Fonts"\nlet s = "Settings"\nlet q = "Quiet mode"\n',
    "Sources/VaneAI/Install.swift": "import vane\npackage enum AIHooks {\n    package static func install() {}\n}\n",
    "Tests/VaneTests/TabTests.swift": "import XCTest\n",
    "docs/BROWSING.md": "# Browsing\n\n## Fonts and colours\n\n**Settings → Appearance → Fonts** [there](#fonts-and-colours)\n",
    "README.md": "# Vane\n\nTurn on **Quiet mode**.\n",
    # Named by check-rules.py, so check-modules.py wants them to exist.
    "Sources/Vane/Motion.swift": "",
    "iOS/Vane/Views.swift": "import SwiftUI\n",
    "Sources/VaneMedia/TabShareCapture.swift": "var link: CADisplayLink?\n",
    ".github/workflows/release.yml": "name: release\n",
}
SLEEP = "try await Task.sleep(for: .seconds(1))"
WEBP = b"RIFF0000WEBPVP8 0000" + bytes(6)

# rule, file, what is added to it (or bytes for a new file, or an (old, new) replacement)
BREAKS = [
    ("module-import", "Sources/Vane/Tabs.swift", "@preconcurrency import VaneAI\n"),
    ("module-layers", "Package.swift", ('name: "vane", dependencies: ["VaneCore"]', 'name: "vane", dependencies: ["VaneCore", "VaneAI"]')),
    ("vane-cross-module", "Package.swift", ('path: "Sources/Vane")', 'path: "Sources/Vane", swiftSettings: library)')),
    ("access-package", "Sources/VaneAI/Install.swift", "public struct Open {}\n"),
    ("package-final", "Sources/Vane/Tabs.swift", "\n@MainActor package class Loose: NSObject {}\n"),
    ("feature-install", "Sources/VaneAI/Install.swift", "package enum Lost {\n    @MainActor package static func install() {}\n}\n"),
    ("hook-location", "Sources/Vane/Tabs.swift", "    package static var ask: (String) -> Void = { _ in }\n"),
    ("per-frame", "Sources/VaneAI/Install.swift", "var link: CADisplayLink?\n"),
    ("motion", "Sources/Vane/Tabs.swift", "withAnimation(.easeOut) { shown = true }\n"),
    ("test-sleep", "Tests/VaneTests/TabTests.swift", SLEEP + "\n"),
    ("test-sleep", "Tests/VaneTests/TabTests.swift", f"func a() {{\n    for t in tabs {{ t.close() }}\n    // Wait for it\n    {SLEEP}\n}}\n"),
    ("test-sleep", "Tests/VaneTests/TabTests.swift", "try? await Task<Never, Never>.sleep(for: .seconds(1))\n"),
    ("motion", "Sources/Vane/Tabs.swift", "func a() {\n    withAnimation(.easeOut) { model.motionShown = list.reduce(0, +) }\n}\n"),
    ("motion", "Sources/Vane/Tabs.swift", "func a() { if Motion.reduced { } }\nfunc b() {\n    withAnimation { on = true }\n}\n"),
    ("motion", "Sources/Vane/Tabs.swift", "struct V {\n    let a = Motion.reduced\n    func b(x: Int,\n           y: Int) {\n        withAnimation(.easeOut) { on = true }\n    }\n}\n"),
    ("motion-ios", "iOS/Vane/Views.swift", ".sheet(isPresented: $on) { Settings() }\n.motionPolicy()\n"),
    ("motion-ios", "iOS/Vane/Views.swift", ".fullScreenCover(isPresented: $on, onDismiss: { off() }) {\n    Scanner { code in go(code) } // .motionPolicy()\n}\n"),
    ("motion-ios", "iOS/Vane/Views.swift", "NavigationLink { History() } label: { Text(title).motionPolicy() }\n"),
    ("motion-ios", "iOS/Vane/Views.swift", ".navigationDestination(for: Int.self) { Page($0) }\n"),
    ("motion-ios", "iOS/Vane/Views.swift", "NavigationLink(destination: Page(value: x)) { Text(title) }\n"),
    ("motion-ios", "iOS/Vane/Views.swift", "let c = UIHostingController(rootView: Page().animation(.snappy, value: on))\n"),
    ("motion-ios", "iOS/Vane/Views.swift", ".sheet(isPresented: $on) { off() } content: { Settings() }\n"),
    ("motion-ios", "iOS/Vane/Views.swift", "let c = UIHostingController(rootView: Page())\n"),
    ("access-package", "Sources/VaneAI/Install.swift", "nonisolated public func open() {}\n"),
    ("access-package", "Sources/VaneAI/Install.swift", "public nonisolated(unsafe) static var open = 1\n"),
    ("hook-location", "Sources/Vane/Tabs.swift", "    static package nonisolated(unsafe) var ask: () -> Void = {}\n"),
    ("blanket-kill", "scripts/clean.sh", "killall -9 Vane\n"),
    ("blanket-kill", "scripts/clean.sh", "kill $(pgrep -x Vane)\n"),
    ("doc-diagram", "docs/BROWSING.md", "```mermaid\nflowchart LR\n  a --> b --> c --> d --> e --> f --> g --> h --> i\n```\n"),
    ("doc-link", "docs/BROWSING.md", "[x][y]\n\n[y]: GONE.md\n"),
    ("doc-new-setting", "Sources/VaneAI/Install.swift", 'SettingsRow(\n    "Loud mode") {}\n'),
    ("doc-new-setting", "Sources/VaneAI/Install.swift", 'SettingsRow("Turn") {}\n'),
    ("release-cache", ".github/workflows/release.yml", "      - uses: actions/cache/save@v6\n"),
    ("doc-image", "docs/images/a.png", b"\x89PNG0000000000000000000000000000"),
    ("doc-image", "docs/images/big.webp", WEBP + b"\x40\x06" + bytes(210 * 1024)),
    ("doc-image", "docs/images/wide.webp", WEBP + b"\x00\x0a" + bytes(9)),
    ("doc-alt", "docs/BROWSING.md", '<img src="https://vane.so/a.webp">\n'),
    ("doc-diagram", "docs/BROWSING.md", "```mermaid\nflowchart LR\n" + "".join(f"  n{i}[N]\n" for i in range(9)) + "```\n"),
    ("doc-link", "docs/BROWSING.md", "[x](GONE.md)\n"),
    ("doc-link", "docs/BROWSING.md", "[x](#no-such-heading)\n"),
    ("doc-label", "docs/BROWSING.md", "**Settings → Apearance**\n"),
    ("doc-stale", "Sources/Vane/Tabs.swift", ('let q = "Quiet mode"\n', "")),
    ("doc-stale", "Sources/Vane/Tabs.swift", ('"Quiet mode"', '"Quiet mode could not start"')),
    ("doc-new-setting", "Sources/VaneAI/Install.swift", 'SettingsRow("Loud mode") {}\n'),
]
PASSES = [
    ("Sources/Vane/Tabs.swift", "withAnimation(Motion.reduced ? nil : Look.quick) { shown = true }\n// withAnimation(.easeOut) { }\n"),
    ("Tests/VaneTests/TabTests.swift", f"while !ready {{\n    {SLEEP}\n}}\n" + "\n" * 9 + f"{SLEEP} // delay: nothing may open meanwhile\n"),
    ("Tests/VaneTests/TabTests.swift", "while !ready {\n" + "    step()\n" * 9 + f"    if slow {{ {SLEEP} }}\n}}\n"),
    ("Sources/Vane/Tabs.swift", "func a() {\n    let animation = Motion.reduced ? nil : Look.quick\n    withAnimation(animation) { on = true }\n}\n"),
    ("Sources/Vane/Tabs.swift", "func b() {\n    withAnimation(\n        reduceMotion ? nil : Look.quick) { on = true }\n}\n"),
    ("Sources/Vane/Tabs.swift", "func c() {\n    if reduceMotion { on = true } else { withAnimation(.easeOut) { on = true } }\n}\n"),
    ("Sources/Vane/Tabs.swift", 'func d() {\n    let animation = Motion.reduced ? nil : Look.quick\n    let js = #"""\n{ a[href*="#"]\n"""#\n    var t: Task?\n'
     "    if y { var x = 1; go(x) } else { withAnimation(animation) { on = true } }\n}\n"),
    ("Tests/VaneTests/TabTests.swift", f"while !tabs.contains(where: {{ $0.ready }}) {{ {SLEEP} }}\nwhile now < deadline,\n      loading {{ {SLEEP} }}\nwhile !a\n      && b {{ {SLEEP} }}\n"),
    ("Sources/Vane/Tabs.swift", ('"Quiet mode"', '" · Quiet mode"')),
    ("docs/BROWSING.md", "[a](<BROWSING.md>) [b](/docs/BROWSING.md#fonts-and-colours)\n\n```mermaid\n```\n"),
    ("iOS/Vane/Views.swift", ".sheet(isPresented: $on, onDismiss: { off() }) { if on { Settings().motionPolicy() } }\n"
     "NavigationLink(\"History\") {\n    History { dismiss() }.motionPolicy()\n}\nNavigationLink(value: 1) { Text(title) }\n"
     "UIHostingController(rootView: Page().motionPolicy())\n// .sheet(isPresented: $on) { Settings() }\n"),
    ("iOS/Vane/Views.swift", ".sheet(isPresented: $on) { off() } content: { Settings().motionPolicy() }\nif style == .popover { a() }\n"
     "switch style { case .sheet(let id): go(id) }\nextension UIHostingController { }\nNavigationLink(title(1), value: 1)\n"),
    ("docs/images/fine.webp", WEBP + b"\x40\x06" + bytes(9)),
    ("scripts/clean.sh", 'kill -TERM "$pid"\n'),
    ("Sources/VaneAI/Install.swift", 'SettingsRow("Fonts") {}\n'),
]

BLOCKED = [
    "git commit --no-verify -m x", "git commit -anm x", "cd a && git push --no-verify", "git -c core.hooksPath=/dev/null commit -m x",
    "git config core.hooksPath /dev/null", "git config --unset core.hooksPath", "bash -c 'git commit -n -m x'",
    "killall Vane", "sleep 1; /usr/bin/pkill -f vane", "git -C a worktree remove --force b",
    'out="$(git push --no-verify 2>&1)"', "bash -lc 'git push --no-verify'", "timeout 60 git commit --no-verify",
    "git --git-dir .git commit --no-verify", "kill $(pgrep -x Vane)", "pgrep -x Vane | xargs kill -9", "osascript -e 'quit app \"Vane\"'",
    "while ! gh pr merge 5; do sleep 1; done", "gh api -X PUT repos/o/r/pulls/5/merge -f merge_method=merge",
    "echo a # it's fine\ngit push --no-verify", "gh pr merge 5", "gh pr merge 5 --squash --admin", "gh api -X DELETE repos/a/b/branches/main/protection",
]
ALLOWED = [
    "git commit -m 'never use --no-verify or killall Vane'", "git commit -am 'n'", "git commit -F - <<'EOF'\nkillall Vane\nEOF",
    "git commit -m Tidy -m '- Renames the button'", "git commit -F - <<\\EOF\nkillall Vane\nEOF", "git commit -F - <<'END-MSG'\nkillall Vane\nEND-MSG",
    "git push -n", "git log -n 3", "git config core.hooksPath .githooks", "git config --get core.hooksPath", "git config core.hooksPath",
    "gh pr merge 5 --squash", "gh api repos/a/b/branches/main/protection", "git worktree remove a", "grep -rn 'pkill vane' docs",
    "git config --get core.hooksPath 2>/dev/null", "git grep core.hooksPath docs", "git log --grep core.hooksPath main",
    "gh pr merge 5 -sd", "gh pr merge --help", "git commit -uno -m x", "pgrep -x Vane; kill 123",
    "# don't skip\ngit commit -m 'explain why --no-verify is refused'", "git commit -m \"$(cat <<'EOF'\nnot killall Vane\nEOF\n)\"",
    "kill -TERM 123", "echo 'unbalanced",
]

ENV = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "CLAUDE", "CODEX", "GITHUB_"))}
ENV.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_SYSTEM=os.devnull, **{
    f"GIT_{who}_{what}": "test@example.invalid" for who in ("AUTHOR", "COMMITTER") for what in ("NAME", "EMAIL")})


def run(where, *command, env=None, **options):
    return subprocess.run(command, cwd=where, env={**ENV, **(env or {})}, capture_output=True, text=True, **options)


def write(root, changes):
    for name, change in changes:
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(change, bytes):
            path.write_bytes(change)
        elif isinstance(change, tuple):
            text = path.read_text()
            assert change[0] in text, change
            path.write_text(text.replace(*change))
        else:
            path.write_text((path.read_text() if path.exists() else "") + change)


def repository(folder):
    root = pathlib.Path(folder)
    write(root, GOOD.items())
    for name in ("scripts/check-rules.py", "scripts/check-modules.py", ".githooks/pre-commit", ".githooks/pre-push"):
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(ROOT / name, root / name)
    # check-modules.py reads these; what it checks has nothing to do with this test.
    write(root, [("make-app.sh", ""), ("AGENTS.md", ""), ("iOS/project.yml", "")])
    for command in (["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-qm", "good"],
                    ["update-ref", "refs/remotes/origin/main", "HEAD"], ["switch", "-qc", "task"], ["config", "core.hooksPath", ".githooks"]):
        assert run(root, "git", *command).returncode == 0, command
    return root


def reported(output):
    return set(re.findall(r"^\S+:\d+: \[([\w-]+)\]", output, re.M))


def change(changes, expected):
    """The rules reported for a branch that makes `changes` to a clean project."""
    with tempfile.TemporaryDirectory() as folder:
        root = repository(folder)
        write(root, changes)
        run(root, "git", "add", "-A")
        run(root, "git", "commit", "-qnm", "change")
        result = run(root, sys.executable, "scripts/check-rules.py", "--base", "main")
        assert reported(result.stdout) == expected, (changes, expected, result.stdout, result.stderr)
        assert result.returncode == (1 if expected else 0), result.stdout + result.stderr


def hooks():
    with tempfile.TemporaryDirectory() as folder:
        root = repository(folder)
        commit = lambda **env: run(root, "git", "commit", "-qm", "x", env=env)
        push = lambda *refs: run(root, "git", "push", "-q", "remote.git", *refs)
        write(root, [("Sources/Vane/Tabs.swift", "withAnimation(.easeOut) { }\n")])
        run(root, "git", "add", "Sources")
        # What is staged counts, not what the file says now.
        write(root, [("Sources/Vane/Tabs.swift", ("withAnimation(.easeOut) { }\n", ""))])
        blocked = commit()
        assert blocked.returncode and "[motion]" in blocked.stdout + blocked.stderr and "Fix:" in blocked.stdout + blocked.stderr, blocked
        run(root, "git", "commit", "-qnm", "skipped the hook")
        run(root, "git", "init", "-q", "--bare", "remote.git")
        refused = push("task")
        assert refused.returncode and "[motion]" in refused.stdout + refused.stderr, refused
        run(root, "git", "reset", "-q", "--hard", "main")
        assert push("task").returncode == 0
        assert "main only takes" in push("task:main").stderr
        assert push("v1.2.3").returncode, "no such tag yet"
        for tag, allowed in (("v1.2.3", True), ("v1.2.5", False), ("v1.3.0", True), ("v1.3", False), ("v1.3.1-nightly.20270101.1", False)):
            run(root, "git", "tag", tag)
            assert (push(tag).returncode == 0) == allowed, tag
            if not allowed:
                run(root, "git", "tag", "-d", tag)
        write(root, [("README.md", "more\n")])
        run(root, "git", "add", "README.md")
        assert run(root, "git", "worktree", "add", "-q", "linked", "-b", "other").returncode == 0
        assert "primary checkout" in commit(CLAUDECODE="1").stderr
        run(root, "git", "switch", "-q", "main")
        assert "you are on main" in commit().stderr
        run(root, "git", "switch", "-q", "task")
        assert commit().returncode == 0
        # Resolving a conflict with main must not blame this branch for main's changes.
        tree = root / "linked"
        write(tree, [("README.md", "theirs\n"), ("Sources/Vane/Tabs.swift", "// theirs\n"), ("scripts/check-rules.py", "# theirs\n")])
        run(tree, "git", "commit", "-qanm", "theirs")
        assert run(root, "git", "merge", "other").returncode
        (root / "README.md").write_text("# Vane\n\nTurn on **Quiet mode**.\n")
        run(root, "git", "add", "README.md")
        merged = commit()
        assert merged.returncode == 0, merged


def guard(call, blocked):
    result = run(ROOT, sys.executable, str(SCRIPTS / "agent-guard.py"), input=json.dumps(call))
    assert result.returncode == (2 if blocked else 0), (call, result.stderr)
    assert not blocked or "Fix:" in result.stderr


def main():
    jobs = [(change, [(path, what)], {rule}) for rule, path, what in BREAKS]
    jobs += [(change, PASSES, set()), (hooks,)]
    jobs += [(change, [("scripts/check-rules.py", "# looser\n"), ("Sources/Vane/Tabs.swift", "// x\n")], {"rules-alone"})]
    jobs += [(guard, {"tool_name": "Bash", "tool_input": {"command": c}}, True) for c in BLOCKED]
    jobs += [(guard, {"tool_name": "Bash", "tool_input": {"command": c}}, False) for c in ALLOWED]
    merge = "mcp__t3-code__pull_request_merge"
    jobs += [(guard, {"tool_name": merge, "tool_input": {"method": m}}, m != "squash") for m in ("merge", "squash")]
    listed = set(re.findall(r'^    "([\w-]+)": \(', (SCRIPTS / "check-rules.py").read_text(), re.M))
    untested = listed - {rule for rule, _, _ in BREAKS} - {"rules-alone"}
    assert not untested, f"rules without a test: {untested}"
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        waiting = [pool.submit(*job) for job in jobs]
    failed = [f.exception() for f in waiting if f.exception()]
    for error in failed:
        print("FAILED", repr(error)[:1500], file=sys.stderr)
    print(f"{len(jobs) - len(failed)} of {len(jobs)} rule tests passed.")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
