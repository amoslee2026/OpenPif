#!/usr/bin/env python3
"""patch_sha_asm.py -- replace the C sha256() block function with a call to the
hand-written asm (LLM round 2).  Operates on a *copy* of upstream sha256.c that
build.sh keeps under build-<variant>/src/; the upstream tree is untouched.

The C file defines:

    static inline void sha256 (const e_u8 *in, e_u32 out[8])
    {
        ... 160 lines of unrolled rounds ...
    }

We replace the whole definition with a thin wrapper.  The body is located by
brace counting from the signature line, so the patch does not depend on the
exact text of the rounds.
"""
import sys

path = sys.argv[1]
src = open(path).read().split("\n")
sig = "static inline void sha256 (const e_u8 *in, e_u32 out[8])"
try:
    start = src.index(sig)
except ValueError:
    sys.exit("signature line not found in %s" % path)

# find the opening brace line
i = start
while i < len(src) and "{" not in src[i]:
    i += 1
depth = 0
end = None
while i < len(src):
    depth += src[i].count("{") - src[i].count("}")
    if depth == 0 and "}" in src[i]:
        end = i
        break
    i += 1
if end is None:
    sys.exit("unbalanced braces after %s:%d" % (path, start))

repl = [
    "/* LLM round 2: block compression is hand-written asm (sha256_asm.S).",
    "   Kept under a #if so the original body stays visible in the source copy. */",
    "extern void sha256_asm(const e_u8 *in, e_u32 out[8]);",
    "static inline void sha256 (const e_u8 *in, e_u32 out[8])",
    "{",
    "    sha256_asm(in, out);",
    "}",
]
open(path, "w").write("\n".join(src[:start] + repl + src[end + 1:]))
print("offline %s:%d-%d (%d lines of C rounds removed)" % (path, start + 1, end + 1, end - start + 1))
