#!/usr/bin/env python3
"""Compare the machine code of two optimized Vane executables, function by function.

Moving code into another module must not change what the optimizer produces: a call that
was inlined before must still be inlined. This disassembles both binaries, names every
function with its module stripped (vane.Foo and VaneCore.Foo are the same function), and
reports calls that exist only in the new binary — each one is a lost inline or a changed
optimization. Identical code means identical speed, with no benchmark noise.

  scripts/compare-release-code.py BASE_BINARY NEW_BINARY [--modules vane,VaneCore,…]

Exit status 1 when the new binary has calls the base did not (see the printed list).
"""
import argparse
import collections
import re
import subprocess
import sys

CALL = re.compile(r'^\s*(bl|b)\s+0x[0-9a-f]+\s+<([^>+]+)(\+0x[0-9a-f]+)?>')
HEADER = re.compile(r'^(?:[0-9a-f]+ )?<(.+)>:$')
NUMBER = re.compile(r'(#?-?0x[0-9a-f]+|#-?\d+)')


def disassemble(binary):
    """Yield (symbol, [instruction]) for each function in the text section. Identical
    functions the linker folded share one address: every alias gets the shared body."""
    proc = subprocess.Popen(
        ["xcrun", "llvm-objdump", "--disassemble", "--no-show-raw-insn", "--no-leading-addr",
         "--section=__text", binary],
        stdout=subprocess.PIPE, text=True, bufsize=1 << 20)
    names, body = [], []
    for line in proc.stdout:
        line = line.rstrip()
        header = HEADER.match(line)
        if header:
            if body:
                for name in names:
                    yield name, body
                names, body = [], []
            names.append(header.group(1))
        elif names and line.strip():
            body.append(line.strip())
    for name in names:
        yield name, body
    if proc.wait() != 0:
        sys.exit(f"llvm-objdump failed on {binary}")


def demangle(symbols):
    names = sorted(symbols)
    out = subprocess.run(["xcrun", "swift-demangle", "--compact"], input="\n".join(names),
                         capture_output=True, text=True, check=True).stdout.split("\n")
    return dict(zip(names, out))


def load(binary, modules):
    raw = list(disassemble(binary))
    symbols = {name for name, _ in raw}
    for _, body in raw:
        symbols.update(m.group(2) for m in map(CALL.match, body) if m)
    readable = demangle(symbols)
    module = re.compile(r'\b(?:' + "|".join(map(re.escape, modules)) + r')\.')

    def key(symbol):
        return module.sub("M.", readable.get(symbol, symbol))

    functions = {}
    for name, body in raw:
        calls, shape = collections.Counter(), []
        for ins in body:
            call = CALL.match(ins)
            if call:
                # A target with an offset is code the linker merged into the middle of
                # another symbol (no name of its own), not a call to that symbol.
                target = "<inside a merged function>" if call.group(3) else key(call.group(2))
                calls[target] += 1
                shape.append(call.group(1) + " " + target)
            else:
                # Comments carry literal values, such as #line numbers in isolation checks.
                shape.append(NUMBER.sub("#", ins.split("<")[0].split(";")[0]).strip())
        functions[key(name)] = (calls, shape)
    return functions


def structure(functions):
    """A function's code with call targets blanked. A short stub that only jumps to
    another function counts as that function: which twin of a folded pair keeps the body
    and which becomes the jump is arbitrary from one link to the next."""
    memo = {}

    def resolve(name, depth=0):
        if name not in memo:
            shape = functions[name][1]
            last = shape[-1] if shape else ""
            if depth < 4 and len(shape) <= 12 and last.startswith("b ") and last[2:] in functions:
                memo[name] = resolve(last[2:], depth + 1)
            elif len(shape) <= 12 and last.startswith("b merged "):
                # LLVM merges near-identical functions within one module into a shared body
                # with the differences passed as arguments; which ones merge depends on what
                # else the module holds. The unmerged copy runs the same code directly.
                memo[name] = ("merged",)
            else:
                memo[name] = tuple("call" if i.startswith(("bl ", "b ")) else i for i in shape)
        return memo[name]
    return resolve


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("base")
    parser.add_argument("new")
    parser.add_argument("--modules", default="vane,VaneCore,VaneDesign",
                        help="module names to treat as one (comma-separated)")
    parser.add_argument("--show", type=int, default=40, help="how many differences to print")
    parser.add_argument("--hot", help="regex of functions that must be unchanged (per-frame code)")
    args = parser.parse_args()
    modules = [m for m in args.modules.split(",") if m]
    base, new = load(args.base, modules), load(args.new, modules)

    common = base.keys() & new.keys()
    old_code, new_code = structure(base), structure(new)
    changed = sorted((f for f in common if old_code(f) != new_code(f)
                      and "merged" not in (old_code(f)[:1] + new_code(f)[:1])),
                     key=lambda f: len(old_code(f)) - len(new_code(f)))
    size = lambda fs: sum(len(shape) for _, shape in fs.values())
    print(f"functions: base {len(base)}, new {len(new)}, in both {len(common)}, changed {len(changed)}")
    print(f"instructions: base {size(base)}, new {size(new)}")
    only_new = sorted(new.keys() - base.keys())
    only_base = sorted(base.keys() - new.keys())
    print(f"only in new: {len(only_new)}, only in base: {len(only_base)}")
    if args.hot:
        hot = re.compile(args.hot)
        changed = [f for f in changed if hot.search(f)]
        print(f"changed hot-path functions (matching --hot): {len(changed)}")
        for f in changed[:args.show]:
            print(f"  {len(old_code(f))} → {len(new_code(f))} instructions  {f[:140]}")
    # Calls that exist only in the new binary are candidate lost inlines.
    more_calls = [f for f in changed if sum(new[f][0].values()) > sum(base[f][0].values())]
    print(f"changed functions that make more calls than before: {len(more_calls)}")
    for f in sorted(more_calls, key=lambda f: sum(base[f][0].values()) - sum(new[f][0].values()))[:args.show]:
        print(f"  {sum(base[f][0].values())} → {sum(new[f][0].values())} calls, "
              f"{len(old_code(f))} → {len(new_code(f))} instructions  {f[:120]}")
    for title, names in (("only in new", only_new), ("only in base", only_base)):
        if names:
            print(f"{title} (first {min(len(names), args.show)}):")
            for n in names[:args.show]:
                print(f"  {n[:150]}")
    return 1 if (changed if args.hot else more_calls) else 0


if __name__ == "__main__":
    sys.exit(main())
