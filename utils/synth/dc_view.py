#!/usr/bin/env python3
"""dc_view.py — 为 DC 生成「综合视图」：只做声明前移（declaration hoisting）。

背景：DC（V-2023.12）的 SV 前端按出现顺序解析声明。RTL 里在模块作用域较晚位置
声明、却在更早的组合逻辑/端口连接里使用的信号，会先被当成隐式 wire（VER-936），
随后声明为变量时报 `VER-954 register symbol already defined` 或
`VER-956 The symbol ... is not defined`，analyze 失败 ⇒ elaborate 无 pvl
（ELAB-320）⇒ link 无设计（UID-4）。

本工具把 DC 报错的那几行声明**原样**搬到首次使用之前，行为完全等价（SV 作用域
规则里声明位置对语义无影响），不改任何赋值/条件/参数。生成物放在独立目录，
`rtl/` 本身一字不改。每条规则都断言「声明行恰好出现 1 次、锚点恰好出现 1 次」，
否则报错退出，避免静默匹配错位置。

用法：
  python3 utils/synth/dc_view.py --rtl rtl --out logs/synth/view \
      --filelist logs/synth/run-*/filelist.f
输出：<out>/rtl/... 视图文件 + <out>/manifest.json；若给 --filelist，把其中被搬动
的文件路径改写为视图路径（相对 src/）。
"""
import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

# relpath -> (锚点正则(在此行之前插入), [声明行正则...])
HOISTS = {  # relpath -> (anchor regex, [declaration line regexes])
    # openpif_fetch_pipe.sv：`f4_load_ok` 是声明锚点（2026-12-08 实测 1059 行）；
    # grp_valid_q(1057) / al_seq(1058) 现已在其**之前** ⇒ 本规则是 no-op（保留以防回退）。
    "rtl/frontend/openpif_fetch_pipe.sv": (
        r"^\s*logic\s+f4_load_ok;\s*$",
        [
            r"^\s*logic\s+grp_valid_q;\s*(?://.*)?$",
            r"^\s*logic\s+\[3:0\]\s+al_seq;\s*(?://.*)?$",
        ],
    ),
    # u_exec_top 的端口连接使用 fpu_fp_wb{,1}_rob；声明在 2273 / 2274 行（实例 2307），
    # 即声明已在实例之前 ⇒ no-op。
    # 实例名在**下一行**（`openpif_exec_top #(` 之后的多行参数表，`    ) u_exec_top (`），
    # 锚点必须匹配 `) u_exec_top (` 这一行；旧正则匹配 `openpif_exec_top\s+u_exec_top` 0 命中。
    "rtl/core/openpif_core_top.sv": (
        r"^\s*\)\s*u_exec_top\s*\(\s*$",
        [
            r"^\s*logic\s+\[ROB_W-1:0\]\s+fpu_fp_wb_rob;\s*(?://.*)?$",
            r"^\s*logic\s+\[ROB_W-1:0\]\s+fpu_fp_wb1_rob;\s*(?://.*)?$",
        ],
    ),
}


def sha256_file(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def apply_hoists(root: Path, rel: str, out_root: Path) -> dict:
    """把 rel 的声明行搬到锚点（首次使用）之前；已是合法顺序则原样输出（no-op）。"""
    src = root / rel
    lines = src.read_text(encoding="utf-8").splitlines(keepends=True)
    anchor_re, decl_res = HOISTS[rel]

    moved = []  # type: list
    moved_idx = []  # type: list
    kept = []  # type: list
    for i, line in enumerate(lines):
        if any(re.match(r, line.rstrip("\n")) for r in decl_res):
            moved.append(line)
            moved_idx.append(i)
        else:
            kept.append(line)
    if len(moved) != len(decl_res):
        raise SystemExit(
            "dc_view: %s: expected %d declaration line(s), got %d: %r"
            % (rel, len(decl_res), len(moved), moved)
        )
    anchor_orig = [i for i, l in enumerate(lines) if re.match(anchor_re, l.rstrip("\n"))]
    # no-op 判定先于锚点断言：声明已全部在锚点之前 ⇒ DC 不会报「先用后声明」，锚点即使
    # 因 RTL 改写而失效也不需要视图副本（只需告警），否则一次无关的 RTL 修改就会让
    # `VIEW=1` 直接中止（旧行为：anchor matched 0 lines ⇒ SystemExit）。
    if moved_idx and anchor_orig and max(moved_idx) < anchor_orig[0]:
        return {
            "src": rel,
            "view": None,
            "noop": True,
            "src_sha256": sha256_file(src),
            "view_sha256": sha256_file(src),
            "moved_declarations": [m.strip() for m in moved],
            "inserted_before_line": anchor_orig[0] + 1,
            "anchor": anchor_re,
            "declared_at_lines": [i + 1 for i in moved_idx],
        }
    if len(anchor_orig) != 1:
        raise SystemExit(
            "dc_view: %s: anchor %r matched %d lines" % (rel, anchor_re, len(anchor_orig))
        )
    anchor_idx = [i for i, l in enumerate(kept) if re.match(anchor_re, l.rstrip("\n"))]
    at = anchor_idx[0]

    rec = {
        "src": rel,
        "view": None,
        "noop": False,
        "src_sha256": sha256_file(src),
        "view_sha256": None,
        "moved_declarations": [m.strip() for m in moved],
        "inserted_before_line": at + 1,
        "anchor": anchor_re,
        "declared_at_lines": [i + 1 for i in moved_idx],
    }
    # 声明本来就都在锚点之前：上面已提前返回（noop），此处只处理需要搬动的路径。

    new_lines = kept[:at] + moved + kept[at:]
    dst = out_root / rel
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_text("".join(new_lines), encoding="utf-8")
    rec["view"] = str(dst.relative_to(out_root))
    rec["view_sha256"] = sha256_file(dst)
    return rec


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=".", help="repo root that contains rtl/")
    ap.add_argument("--out", required=True, help="view dir, must be named 'view'")
    ap.add_argument("--filelist")
    args = ap.parse_args()

    root = Path(args.root)
    out_root = Path(args.out)
    if out_root.name != "view":
        raise SystemExit(f"dc_view: --out must end in /view (got {out_root})")
    out_root.mkdir(parents=True, exist_ok=True)

    records = []
    repl = {}
    for rel in HOISTS:
        if not (root / rel).exists():
            raise SystemExit(f"dc_view: missing source {root / rel}")
        rec = apply_hoists(root, rel, out_root)
        records.append(rec)
        if not rec["noop"]:
            repl[rel] = "view/" + rel

    manifest = {
        "note": "declaration hoisting only; no behavior change",
        "files": records,
    }
    (out_root / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    if args.filelist:
        fl = Path(args.filelist)
        out_lines = []
        n = 0
        for line in fl.read_text(encoding="utf-8").splitlines():
            key = line.strip()
            if key in repl:
                out_lines.append(repl[key])
                n += 1
            else:
                out_lines.append(line)
        if n != len(repl):
            raise SystemExit(
                "dc_view: filelist %s: rewrote %d entries, expected %d"
                % (fl, n, len(repl))
            )
        fl.write_text("\n".join(out_lines) + "\n", encoding="utf-8")

    for rec in records:
        if rec["noop"]:
            print("[dc_view] %s: already ordered, no view copy" % rec["src"])
        else:
            print("[dc_view] %s -> %s (moved %d decls before line %d)"
                  % (rec["src"], rec["view"], len(rec["moved_declarations"]),
                     rec["inserted_before_line"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
