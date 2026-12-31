#!/usr/bin/env python3
"""Refuses agent commands the project rules forbid (.claude/settings.json, PreToolUse).

Reads the tool call as JSON on stdin. Exit 2 blocks it and shows the agent the reason.
A guard rail, not a sandbox: a command hidden in a script gets past. What matters for the
code is checked again by CI.
"""
import json
import re
import sys

PREFIXES = re.compile(r"\w+=|(?:sudo|command|exec|env|nohup|time|timeout|nice|then|do|else|if|elif|while|until|!|\{)$")


def closing(text, i):
    """The end of the $( … ) whose contents start at i."""
    depth, quote = 1, ""
    while i < len(text):
        c = text[i]
        if c == "\\" and quote != "'":
            i += 1
        elif quote:
            quote = "" if c == quote else quote
        elif c in "'\"":
            quote = c
        elif c in "()":
            depth += 1 if c == "(" else -1
            if not depth:
                return i
        i += 1
    return len(text)


def commands(text, depth=0):
    """Each simple command as a list of words, those inside $( … ) and `sh -c` included.
    Quoted text stays part of its word; comments, redirections and heredoc bodies are dropped."""
    if depth > 4:
        return
    text = re.sub(r"<<-?\s*\\?(['\"]?)([\w-]+)\1([^\n]*)\n(?:.*?\n)??\s*\2(?=\n|\)|$)", r"\3", text, flags=re.S)
    words, word, quote, skip, inner, i = [], None, "", False, [], 0
    text += "\n"
    while i < len(text):
        c = text[i]
        if c == "\\" and quote != "'":
            if text[i + 1:i + 2] != "\n":
                word = (word or "") + text[i + 1:i + 2]
            i += 2
            continue
        if quote != "'" and (text.startswith("$(", i) or c == "`"):
            end = closing(text, i + 2) if c == "$" else (text.find("`", i + 1) + 1 or len(text)) - 1
            inner.append(text[i + (2 if c == "$" else 1):end])
            word = (word or "") + text[i:end + 1]
            i = end + 1
            continue
        if quote:
            quote, word = ("", word) if c == quote else (quote, word + c)
        elif c in "'\"":
            quote, word = c, word or ""
        elif c == "#" and word is None:
            i = text.index("\n", i)
            continue
        elif c in "<>":
            word = None if word and word.isdigit() else word
            if word is not None and not skip:
                words.append(word)
            word, skip = None, True
            while text[i + 1] in "<>&|":
                i += 1
        elif c.isspace() or c in ";&|()":
            if word is not None:
                if not skip:
                    words.append(word)
                word, skip = None, False
            if c not in " \t":
                skip = False
                yield from simple(words, depth)
                words = []
        else:
            word = (word or "") + c
        i += 1
    yield from simple(words + ([word] if word else []), depth)
    for part in inner:
        yield from commands(part, depth + 1)


def simple(words, depth):
    """A command without what stands in front of it."""
    words = list(words)
    while words and PREFIXES.match(words[0]):
        wrapper = words.pop(0)
        while words and words[0].startswith("-") and wrapper in ("sudo", "env", "timeout", "nice", "command", "exec"):
            option = words.pop(0)
            if words and option in ("-u", "-n", "-k", "-s", "-g") and wrapper != "command":
                words.pop(0)
        if wrapper == "timeout" and words:
            words.pop(0)
    if not words:
        return
    yield words
    if re.search(r"(?:^|/)(?:ba|z|da)?sh$", words[0]):
        flag = next((n for n, w in enumerate(words) if re.match(r"-[a-z]*c$", w)), len(words))
        if flag + 1 < len(words):
            yield from commands(words[flag + 1], depth + 1)
    if words[0] in ("eval", "xargs"):
        yield from commands(" ".join(words[1:]), depth + 1)


def problem(command):
    tool, args = command[0].rsplit("/", 1)[-1], command[1:]
    said = " ".join(args)
    if (tool in ("killall", "pkill") and re.search(r"\bvane\b", said, re.I)
            or tool == "kill" and re.search(r"pgrep.*\bvane\b", said, re.I | re.S)
            or tool == "osascript" and re.search(r"\bquit\b.*\bvane\b|\bvane\b.*\bquit\b", said, re.I | re.S)):
        return ("Stopping Vane by name also quits the user's own browser and other tasks' copies.",
                "Send the signal to the exact PID you launched: kill -TERM <pid>.", "docs/agents/test-apps.md")
    if tool == "git":
        overrides = []
        while args and args[0].startswith("-"):  # git's own options
            takes = args[0] in ("-C", "-c", "--git-dir", "--work-tree", "--namespace")
            overrides += args[1:2] if args[0] == "-c" else []
            args = args[2:] if takes else args[1:]
        lower = [a.lower() for a in args]
        setting = "core.hookspath" in lower and lower[0] == "config"
        value = args[lower.index("core.hookspath") + 1:][:1] if setting else []
        if (value and value != [".githooks"] or setting and {"unset", "--unset", "--unset-all"} & set(lower)
                or any(re.match(r"(?i)core\.hookspath=(?!\.githooks$)", o) for o in overrides)):
            return ("Changing core.hooksPath turns the project's commit and push checks off.",
                    "Leave it at .githooks and fix what the checks report.", "docs/agents/enforcement.md")
        action = args[0] if args else ""
        skips = "--no-verify" in args or action == "commit" and any(
            re.match(r"-[a-zA-Z]+$", a) and re.match(r"-[^mFCctuS]*n", a) for a in args[1:])
        if action in ("commit", "push", "merge", "am", "rebase") and skips:
            return ("Skipping the hooks skips the project rules; CI would fail on the same problem later.",
                    "Fix what the hook reports, then run the command without that option.", "docs/agents/enforcement.md")
        if args[:2] == ["worktree", "remove"] and {"-f", "--force", "-ff"} & set(args):
            return ("Forced removal deletes uncommitted work.",
                    "Preserve or commit the work, then remove the worktree without force.", "docs/agents/worktrees.md")
    if tool == "gh":
        if args[:2] == ["pr", "merge"] and not {"--help", "-h"} & set(args):
            if "--admin" in args:
                return ("--admin merges past the required checks.", "Wait for `checks` to pass.", "docs/agents/workflow.md")
            if not {"--squash", "--disable-auto"} & set(args) and not any(re.match(r"-[a-zA-Z]*s", a) for a in args):
                return ("main only takes squash merges.", "Add --squash.", "docs/agents/workflow.md")
        writes = any(re.match(r"-[fF]|--(?:raw-)?field|--input", a) for a in args) or re.search(
            r"(?:-X|--method)[ =]?(?:PUT|POST|PATCH|DELETE)", " ".join(args), re.I)
        if args[:1] == ["api"] and writes and re.search(r"/pulls/\d+/merge\b", said) and "merge_method=squash" not in said:
            return ("main only takes squash merges.", "Use: gh pr merge <number> --squash", "docs/agents/workflow.md")
        if args[:1] == ["api"] and writes and re.search(r"/(?:protection|rulesets)\b", " ".join(args)):
            return ("Branch protection is what makes the required checks required.",
                    "Leave it as it is; only the user changes it.", "docs/agents/workflow.md")
    return None


def main():
    call = json.load(sys.stdin)
    name, given = call.get("tool_name", ""), call.get("tool_input") or {}
    found = None
    if name == "Bash":
        every = list(commands(given.get("command", "")))
        if any(c[0] == "xargs" and "kill" in c for c in every):  # its targets come from the pipe
            every += [["kill", *c] for c in every if c[0] == "pgrep"]
        found = next(filter(None, map(problem, every)), None)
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
