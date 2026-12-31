#!/usr/bin/env python3
"""Module rules the Swift compiler does not enforce (docs/agents/modules.md).

- Each module under Sources/ stays within its line budget, so no module grows back into
  a single compile that needs more memory than a CI runner has.
- VaneCore imports no platform UI framework: the iOS app compiles that folder as-is.
- Every Sources/…/*.swift path named by a script, workflow, project file or doc still exists,
  so moving a file into another module cannot silently break a harness that compiles it.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
# Lines of Swift per module. The app module's budget only goes down as features move out.
BUDGET = {"Vane": 175_000}
DEFAULT_BUDGET = 60_000
PLATFORM_NEUTRAL = {"VaneCore": {"AppKit", "Cocoa", "UIKit", "SwiftUI", "Carbon"}}
PATH_REFERENCES = ["scripts", "make-app.sh", ".github", "iOS/project.yml", "Tests", "docs", "AGENTS.md", "README.md"]


def main():
    problems = []
    for module in sorted(p for p in (ROOT / "Sources").iterdir() if p.is_dir()):
        files = list(module.rglob("*.swift"))
        if not files:
            continue
        lines = sum(f.read_text(errors="ignore").count("\n") for f in files)
        budget = BUDGET.get(module.name, DEFAULT_BUDGET)
        print(f"{module.name}: {lines} lines (budget {budget})")
        if lines > budget:
            problems.append(f"{module.name} has {lines} lines, over its {budget} budget: "
                            "move a feature into its own module (docs/agents/modules.md)")
        banned = PLATFORM_NEUTRAL.get(module.name, set())
        for f in files:
            for name in re.findall(r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|private|fileprivate)\s+)?"
                                   r"import\s+(?:(?:class|struct|enum|protocol|func|var|let|typealias)\s+)?(\w+)", f.read_text(errors="ignore"), re.M):
                if name in banned:
                    problems.append(f"{f.relative_to(ROOT)} imports {name}; {module.name} must build for iOS too")

    pattern = re.compile(r"Sources/[A-Za-z0-9_]+/[A-Za-z0-9_/]+\.swift")
    for ref in PATH_REFERENCES:
        base = ROOT / ref
        for f in ([base] if base.is_file() else base.rglob("*")):
            if f.name == "test-check-rules.py":  # its paths belong to made-up projects
                continue
            if not f.is_file() or f.suffix in {".png", ".json", ".car", ".icns"} or "/." in str(f.relative_to(ROOT)):
                continue
            try:
                text = f.read_text()
            except (UnicodeDecodeError, OSError):
                continue
            for path in set(pattern.findall(text)):
                if not (ROOT / path).exists():
                    problems.append(f"{f.relative_to(ROOT)} names {path}, which does not exist")

    for p in problems:
        print(f"::error::{p}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
