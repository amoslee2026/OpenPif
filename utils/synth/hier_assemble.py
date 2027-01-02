#!/usr/bin/env python3
"""hier_assemble.py — 把「顶层 glue 网表 + 各块独立综合网表」拼成一份层次网表

为什么需要它（VERIFIED 2026-12-07）：
  DC 里把块级 ddc 读回顶层再 link 这条路走不通：
    * 参数化块：实例要求 `<mod>_<param-spec>` 且参数表必须一致，块级 ddc 是默认参数版
      ⇒ link 报 LINK-17 把两者分家（instance 仍绑 RTL 版）；
    * 普通名块：read_ddc 的副本被 WORK 里的 RTL 版遮住（UIO-92「ddc 版将被忽略」）。
  ⇒ 由本脚本在**文本层**做模块级拼装：glue 网表里对块的引用名是 mangle 名，把块 .syn.v
  顶层模块声明改成同一个名字后拼进来即可（端口由同一处 RTL 决定，宽度一致）。
  PrimeTime 按模块名解析、不做参数检查，因此 link_design 会把它们接上。

用法：
  python3 utils/synth/hier_assemble.py \
      --glue logs/synth/hier/glue/top_link/netlist/openpif_core_top.glue.v \
      --block openpif_fetch_top:openpif_fetch_top:logs/.../openpif_fetch_top.syn.v \
      --block openpif_l2_top:openpif_l2_top_1_1_1_0_128_411242:logs/.../openpif_l2_top.syn.v \
      --out  logs/synth/hier/openpif_core_top.hier.v

--block 的第三段缺省可用 `-`（表示与模块同名，仅去重不改名）。
"""
import argparse
import os
import re
import sys

MOD_RE = re.compile(r"^\s*module\s+([A-Za-z_][\w$]*)")


def split_modules(text):
    """把一段 Verilog 文本按 module 切开：返回 [(name, text_with_module_decl)]。
    DC 的 write 输出每个 module 以 `module name` 起、`endmodule` 止；注释/`timescale` 归到
    前一个 module 之前（作为 preamble 丢掉即可，不影响解析）。
    """
    out = []

    def flush(name, buf):
        body = "".join(buf)
        # 原文每个 module 自带 endmodule；只有被截断时（文件结尾缺 endmodule）才补一个
        if not any(l.strip().startswith("endmodule") for l in buf[-3:]):
            body += "endmodule\n"
        out.append((name, body))

    cur = None
    buf = []
    for line in text.splitlines(True):
        m = MOD_RE.match(line)
        if m:
            if cur is not None:
                flush(cur, buf)
            cur = m.group(1)
            buf = [line]
        elif cur is not None:
            buf.append(line)
    if cur is not None:
        flush(cur, buf)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--glue", required=True)
    ap.add_argument("--block", action="append", default=[],
                    help="plain_name:used_name:path")
    ap.add_argument("--out", required=True)
    ap.add_argument("--report", default="")
    args = ap.parse_args()

    if not os.path.exists(args.glue):
        sys.exit("glue netlist not found: %s" % args.glue)
    glue_text = open(args.glue, encoding="utf-8", errors="replace").read()
    modules = split_modules(glue_text)
    defined = {n for n, _ in modules}
    print("glue: modules=%d" % len(modules))

    out_parts = [t for _, t in modules]
    idx = {n: i for i, (n, _) in enumerate(modules)}   # module -> out_parts 下标

    def is_stub(text):
        """glue 里对「已删掉的块 design」会写成只有端口声明的空模块 ⇒ 必须用块网表替换。"""
        body = [l for l in text.splitlines() if l.strip() and not l.strip().startswith("module")]
        # 端口行 + endmodule ⇒ 非空行数 <= 3 视为黑盒壳
        return len(body) <= 3
    added, renamed, dup, replaced = [], [], [], []
    for spec in args.block:
        parts = spec.split(":")
        if len(parts) != 3:
            sys.exit("bad --block spec (want plain:used:path): %s" % spec)
        plain, used, path = parts
        if not os.path.exists(path):
            # 本轮口径下 glue 已把块一起映射（§2.2）⇒ 块网表纯粹是可选补充。
            # 缺块网表但 glue 里已有非空同名模块时跳过；glue 里也没有就报错。
            have = None
            for nm in (used, plain):
                if nm in defined and not is_stub(out_parts[idx[nm]]):
                    have = nm
                    break
            if have:
                print("block %s: netlist missing, glue already defines %s (skip)" % (plain, have))
                dup.append(have)
                continue
            sys.exit("block netlist not found and glue has no body: %s" % path)
        text = open(path, encoding="utf-8", errors="replace").read()
        blkmods = split_modules(text)
        if not blkmods:
            sys.exit("no module found in %s" % path)
        names = [n for n, _ in blkmods]
        if plain not in names:
            sys.exit("module %s not found in %s (have %s)" % (plain, path, names[:4]))
        for n, t in blkmods:
            final = used if (n == plain and used != plain) else n
            exist = final if final in idx else (n if n in idx else None)
            if exist is not None:
                if is_stub(out_parts[idx[exist]]):
                    if final != n:
                        t = re.sub(r"(?m)^(\s*module\s+)%s\b" % re.escape(plain), r"\g<1>" + final, t, count=1)
                        renamed.append("%s->%s" % (n, final))
                    out_parts[idx[exist]] = t
                    replaced.append(exist)
                else:
                    dup.append(exist)
                continue
            if final != n:
                t = re.sub(r"(?m)^(\s*module\s+)%s\b" % re.escape(plain), r"\g<1>" + final, t, count=1)
                renamed.append("%s->%s" % (n, final))
            defined.add(final)
            added.append(final)
            out_parts.append(t)

    with open(args.out, "w", encoding="utf-8") as f:
        f.write("".join(out_parts))

    print("blocks: renamed=%s" % (renamed or "none"))
    print("blocks: added_modules=%d  replaced_stubs=%d  skipped_duplicates=%d"
          % (len(added), len(replaced), len(dup)))
    if replaced:
        print("replaced-stubs: %s" % ", ".join(sorted(set(replaced))[:10]))
    if dup:
        print("skip-dups: %s" % ", ".join(sorted(set(dup))[:20]))
    def _ok(spec):
        plain, used = spec.split(":")[0], spec.split(":")[1]
        return used in defined or plain in defined
    missing = [s.split(":")[1] for s in args.block if not _ok(s)]
    if missing:
        print("ERROR: these block modules are still undefined: %s" % missing)
        return 4

    if args.report:
        with open(args.report, "w", encoding="utf-8") as f:
            f.write("glue_modules\t%d\n" % len(modules))
            f.write("block_modules_added\t%d\n" % len(added))
            f.write("duplicates_skipped\t%d\n" % len(dup))
            f.write("renamed\t%s\n" % ",".join(renamed))
            f.write("out\t%s\n" % args.out)
    print("wrote %s (%.1f MB)" % (args.out, os.path.getsize(args.out) / 1e6))
    return 0


if __name__ == "__main__":
    sys.exit(main())
