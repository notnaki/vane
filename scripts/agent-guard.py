#!/usr/bin/env python3
"""Refuses agent commands the project rules forbid (.claude/settings.json, PreToolUse).

Reads the tool call as JSON on stdin. Exit 2 blocks it and shows the agent the reason.
A guard rail, not a sandbox: a command hidden in a script gets past. What matters for the
code is checked again by CI.
"""
import json
import re
import shlex
import sys

SEPARATORS = {";", "&", "&&", "|", "||", "(", ")", "|&", ";;"}


def commands(text, depth=0):
    """Each simple command as a list of words; quoted text stays one word."""
    text = re.sub(r"<<-?\s*(['\"]?)(\w+)\1([^\n]*)\n.*?\n\s*\2(?=\n|$)", r"\3", text, flags=re.S)  # heredoc bodies
    text = text.replace("\\\n", " ").replace("\n", " ; ")
    lexer = shlex.shlex(text, posix=True, punctuation_chars=";&|()")
    lexer.whitespace_split = True
    lexer.commenters = ""
    try:
        words = list(lexer)
    except ValueError:
        words = text.split()
    command = []
    for word in [*words, ";"]:
        if word not in SEPARATORS:
            command.append(word)
            continue
        while command and re.match(r"\w+=|(?:sudo|command|exec|env|nohup|time|then|do|else|if|!|\{)$", command[0]):
            command.pop(0)
        if command:
            yield command
            if re.search(r"(?:^|/)(?:ba|z|da)?sh$", command[0]) and "-c" in command[:-1] and depth < 3:
                yield from commands(command[command.index("-c") + 1], depth + 1)
        command = []


def problem(command):
    tool, args = command[0].rsplit("/", 1)[-1], command[1:]
    if tool in ("killall", "pkill") and re.search(r"\bvane\b", " ".join(args), re.I):
        return (f"`{tool}` on Vane also quits the user's own browser and other tasks' copies.",
                "Send the signal to the exact PID you launched: kill -TERM <pid>.", "docs/agents/test-apps.md")
    if tool == "git":
        lower = [a.lower() for a in args]
        value = args[lower.index("core.hookspath") + 1:][:1] if "core.hookspath" in lower else []
        while args and args[0].startswith("-"):  # git's own options
            args = args[2:] if args[0] in ("-C", "-c") else args[1:]
        if (value and value != [".githooks"] or any(re.match(r"core\.hookspath=(?!\.githooks$)", a) for a in lower)
                or "core.hookspath" in lower and {"unset", "--unset", "--unset-all"} & set(lower)):
            return ("Changing core.hooksPath turns the project's commit and push checks off.",
                    "Leave it at .githooks and fix what the checks report.", "docs/agents/enforcement.md")
        action = args[0] if args else ""
        skips = "--no-verify" in args or action == "commit" and any(
            re.match(r"-[^-mFCct]*n", a) for a in args[1:])
        if action in ("commit", "push", "merge", "am", "rebase") and skips:
            return ("Skipping the hooks skips the project rules; CI would fail on the same problem later.",
                    "Fix what the hook reports, then run the command without that option.", "docs/agents/enforcement.md")
        if args[:2] == ["worktree", "remove"] and {"-f", "--force", "-ff"} & set(args):
            return ("Forced removal deletes uncommitted work.",
                    "Preserve or commit the work, then remove the worktree without force.", "docs/agents/worktrees.md")
    if tool == "gh":
        if args[:2] == ["pr", "merge"]:
            if "--admin" in args:
                return ("--admin merges past the required checks.", "Wait for `checks` to pass.", "docs/agents/workflow.md")
            if not {"-s", "--squash", "--disable-auto"} & set(args):
                return ("main only takes squash merges.", "Add --squash.", "docs/agents/workflow.md")
        writes = any(re.match(r"-[fF]|--(?:raw-)?field|--input", a) for a in args) or re.search(
            r"(?:-X|--method)[ =]?(?:PUT|POST|PATCH|DELETE)", " ".join(args), re.I)
        if args[:1] == ["api"] and writes and re.search(r"/(?:protection|rulesets)\b", " ".join(args)):
            return ("Branch protection is what makes the required checks required.",
                    "Leave it as it is; only the user changes it.", "docs/agents/workflow.md")
    return None


def main():
    call = json.load(sys.stdin)
    name, given = call.get("tool_name", ""), call.get("tool_input") or {}
    found = None
    if name == "Bash":
        found = next(filter(None, map(problem, commands(given.get("command", "")))), None)
    elif name.endswith("pull_request_merge") and given.get("method") != "squash":
        found = ("main only takes squash merges.", "Set method to \"squash\".", "docs/agents/workflow.md")
    elif name == "ExitWorktree" and given.get("action") == "remove" and given.get("discard_changes"):
        found = ("This deletes uncommitted work and the branch with it.",
                 "Preserve the work first, or use action \"keep\".", "docs/agents/worktrees.md")
    if found:
        print("Blocked by a project rule. {}\nFix: {}\nRule: {}".format(*found), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
