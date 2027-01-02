#!/usr/bin/env python3
"""Replace selected CoreMark C functions with the asm10 implementations.

The asm10 build links hand-written kernels (matrix_asm10.S / crc_asm10.S /
state_dfa.c) under the *same* symbol names as the C originals, so the C
definitions have to go.  This script wraps exactly those definitions in
`#if 0 ... #endif` inside a throwaway copy of the CoreMark source tree; every
other line of the corpus is untouched, so the program structure, call graph
and data layout are the stock ones.

Usage: patch_extern.py <copy-of-coremark-src>
"""
import os
import re
import sys

# file -> symbols replaced by the asm10 objects
TARGETS = {
    "core_util.c": ["crcu8", "crcu16", "crc16", "crcu32"],
    "core_matrix.c": [
        "matrix_mul_const",
        "matrix_add_const",
        "matrix_mul_vect",
        "matrix_mul_matrix",
        "matrix_mul_matrix_bitextract",
    ],
    "core_state.c": ["core_state_transition"],
}

MARK = "#if 0 /* asm10: replaced by the hand-written kernel of the same name */"


def find_def(lines, sym):
    """Return (start, end) line indices of a `type\\nname(...)` definition."""
    pat = re.compile(r"^%s\s*\(" % re.escape(sym))
    for i, line in enumerate(lines):
        if not pat.match(line):
            continue
        # the return type sits on the previous non-empty line
        start = i - 1
        while start >= 0 and not lines[start].strip():
            start -= 1
        if start < 0:
            raise SystemExit("%s: no return type line for %s" % (sym, sym))
        # brace-match from the first '{'
        depth = 0
        opened = False
        for j in range(i, len(lines)):
            for ch in lines[j]:
                if ch == "{":
                    depth += 1
                    opened = True
                elif ch == "}":
                    depth -= 1
                    if opened and depth == 0:
                        return start, j
        raise SystemExit("%s: unbalanced braces" % sym)
    return None


def main():
    src = sys.argv[1]
    skip = set(sys.argv[2:])
    for fname, syms in TARGETS.items():
        if fname in skip:
            print("skipped %s (requested)" % fname)
            continue
        path = os.path.join(src, fname)
        lines = open(path).read().split("\n")
        for sym in syms:
            got = find_def(lines, sym)
            if got is None:
                raise SystemExit("%s: definition of %s not found" % (fname, sym))
            start, end = got
            if start > 0 and MARK in lines[start - 1]:
                continue
            block = [MARK] + lines[start:end + 1] + ["#endif"]
            lines[start:end + 1] = block
            print("offline %s: %s (lines %d-%d)" % (fname, sym, start + 1, end + 1))
        open(path, "w").write("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
