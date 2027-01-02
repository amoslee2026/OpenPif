#!/usr/bin/env python3
"""gen_sram_blackbox.py — 为 DC 生成 SRAM 阵列的「宏视图」（逐阵列黑盒）。

背景（ledger I-71）：
  RTL 里每个存储阵列是一个 wrapper 模块（`openpif_sram_<array>`），wrapper 内部
  instantiate 行为模型 `openpif_sram_model`，外加 bank 拆分/parity/`all_o` 拼装等
  胶合逻辑。DC 视图希望每个阵列**整体**成为一颗宏：模块名与端口逐位不变，模块体
  `(* blackbox *)`，面积/时序由 `rtl/mem/sram_inventory.json` 的宏数据单独核算，
  不让 DC 去优化阵列内部的 mux/parity 树。

  wrapper 已经是 flop 阵列的「端口封装」，本脚本只做「端口照抄 + 空体」，
  **不**改任何 RTL：生成物放在 logs/synth/sram_blackbox/（不入库），由
  `utils/synth/gen_filelist.py --sram-view blackbox` 引用，`utils/dc_synth.sh`
  负责把它同步到远端 `src/logs/synth/sram_blackbox/`。

端口/参数必须与 wrapper 完全一致（DC 逐一比对端口方向与宽度，不一致即 elaborate
报错），所以这里直接从 wrapper 源文件里**原样截取** module 头（含 #(...) 参数表），
不做宽度重算。模块体只写 `(* blackbox *)`：不要写 `// <vendor> black_box` 这类
pragma 注释——DC 会把它当 pragma 解析并报 VER-294（实测 V-2023.12，见
`utils/synth/openpif_sram_model_stub.sv`）。

用法：
  python3 utils/synth/gen_sram_blackbox.py                  # 生成到默认目录
  python3 utils/synth/gen_sram_blackbox.py --list           # 列表（模块/宏数据）
  python3 utils/synth/gen_sram_blackbox.py --check          # 校验漂移，rc=1 表示过期
  python3 utils/synth/gen_sram_blackbox.py --out-dir D      # 换输出目录
"""
import argparse
import hashlib
import json
import re
import sys
from pathlib import Path
from typing import Dict, List, Optional, Tuple

ROOT = Path(__file__).resolve().parents[2]
MEM_DIR = "rtl/mem"
INVENTORY = "rtl/mem/sram_inventory.json"
DEFAULT_OUT = "logs/synth/sram_blackbox"
MANIFEST = "manifest.json"

BANNER = """\
// 由 utils/synth/gen_sram_blackbox.py 生成，勿手改。
// 用途: DC 综合视图——把 SRAM 阵列当宏处理，不展开内部逻辑。
// 端口: 从 {src} 原样截取（方向/宽度逐位一致）。
// 宏数据: rtl/mem/sram_inventory.json 的 {mid} 行
//         depth={depth} width={width} banks={banks} ports=r{rp}/w{wp} rdlat={rdlat}
//         size_bits={size_bits} check={check}
// 注意: 用 (* blackbox *) 属性；MUST NOT 写 vendor pragma 注释（DC 报 VER-294）。
"""


def _strip_comments_scan(src: str) -> str:
    """把注释字符替换成空格（保持长度/下标不变），便于括号配对扫描。"""
    out = list(src)
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i)
            j = n if j < 0 else j
            for k in range(i, j):
                out[k] = " "
            i = j
        elif c == "/" and i + 1 < n and src[i + 1] == "*":
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            for k in range(i, j):
                if out[k] != "\n":
                    out[k] = " "
            i = j
        elif c in "\"'":
            q = c
            i += 1
            while i < n and src[i] != q:
                i += 2 if src[i] == "\\" else 1
            i += 1
        else:
            i += 1
    return "".join(out)


def extract_module_header(src: str, mod: str) -> str:
    """返回从 `module <mod>` 到端口表结束 `;` 的原文（含参数表），注释保持原样。"""
    scan = _strip_comments_scan(src)
    m = re.search(r"(?m)^[ \t]*module[ \t]+" + re.escape(mod) + r"\b", scan)
    if not m:
        raise ValueError(f"module {mod} not found")
    start = m.start()
    depth = 0
    seen_paren = False
    j = m.end()
    while j < len(scan):
        c = scan[j]
        if c == "(":
            depth += 1
            seen_paren = True
        elif c == ")":
            depth -= 1
            if depth < 0:
                raise ValueError(f"module {mod}: unbalanced ')' at offset {j}")
        elif c == ";" and depth == 0 and seen_paren:
            return src[start:j + 1]
        j += 1
    raise ValueError(f"module {mod}: port list is not terminated by ';'")


def load_inventory(root: Path = ROOT) -> List[dict]:
    inv = json.loads((root / INVENTORY).read_text(encoding="utf-8"))
    mems = inv.get("memories")
    if not isinstance(mems, list) or not mems:
        raise ValueError(f"{INVENTORY}: empty 'memories'")
    return mems


def collect_arrays(root: Path = ROOT) -> Tuple[List[dict], List[str]]:
    """按 inventory 收集阵列；返回 (记录表, 错误)。记录自带 wrapper 源路径与宏数据。"""
    errs: List[str] = []
    mems = load_inventory(root)
    memdir = root / MEM_DIR

    # rtl/mem 下的阵列 wrapper：排除 _bb 孪生、行为模型与 vendor cell。
    on_disk = sorted(
        p.name
        for p in memdir.glob("openpif_sram_*.sv")
        if not p.name.endswith("_bb.sv") and p.name != "openpif_sram_model.sv"
    )
    seen_mod = set()
    recs: List[dict] = []
    for m in mems:
        mod = m.get("rtl_module")
        src = m.get("file")
        if not mod or not src:
            errs.append(f"{INVENTORY}: memory row {m.get('id')} lacks rtl_module/file")
            continue
        if mod in seen_mod:
            errs.append(f"{INVENTORY}: duplicate rtl_module {mod}")
            continue
        seen_mod.add(mod)
        p = root / src
        if not p.is_file():
            errs.append(f"missing wrapper source {src} (for {mod})")
            continue
        recs.append({
            "id": m.get("id", ""),
            "module": mod,
            "source": src,
            "depth": m.get("depth"),
            "width": m.get("width"),
            "banks": m.get("banks"),
            "rd_ports": (m.get("ports") or {}).get("r"),
            "wr_ports": (m.get("ports") or {}).get("w"),
            "rdlat": m.get("rdlat"),
            "size_bits": m.get("size_bits"),
            "check": m.get("check") or {},
            "src_sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
        })

    # 反向校验：每个非 _bb 阵列 wrapper 都必须在 inventory 里有行（防新增阵列漏登记）。
    inv_files = {Path(r["source"]).name for r in recs}
    for name in on_disk:
        if name not in inv_files:
            errs.append(f"rtl/mem/{name} has no row in {INVENTORY}")
    return recs, errs


def render_module(rec: dict, header: str) -> str:
    chk = rec["check"]
    chk_s = "{kind}:{gran_bits}b".format(
        kind=chk.get("kind", "-"), gran_bits=chk.get("gran_bits", "-")
    )
    head = BANNER.format(
        src=rec["source"], mid=rec["id"], depth=rec["depth"], width=rec["width"],
        banks=rec["banks"], rp=rec["rd_ports"], wp=rec["wr_ports"],
        rdlat=rec["rdlat"], size_bits=rec["size_bits"], check=chk_s,
    )
    return (
        head
        + "(* blackbox *)\n"
        + header
        + "\n"
        + "  // 黑盒：无逻辑。面积/时序取 rtl/mem/sram_inventory.json 的宏数据。\n"
        + "endmodule\n"
    )


def generate(root: Path = ROOT, out_dir: Optional[str] = None) -> Tuple[List[str], List[dict]]:
    """生成全部阵列黑盒 + manifest；返回 (文件表(相对 root), 记录表)。出错抛异常。"""
    recs, errs = collect_arrays(root)
    if errs:
        raise ValueError("; ".join(errs))
    od = root / (out_dir or DEFAULT_OUT)
    od.mkdir(parents=True, exist_ok=True)

    paths: List[str] = []
    for rec in recs:
        src = (root / rec["source"]).read_text(encoding="utf-8")
        header = extract_module_header(src, rec["module"])
        if not re.match(r"^[ \t]*module[ \t]+" + re.escape(rec["module"]) + r"\b", header):
            raise ValueError(f"{rec['module']}: header extraction self-check failed")
        text = render_module(rec, header)
        fp = od / f"{rec['module']}.sv"
        fp.write_text(text, encoding="utf-8")
        paths.append(fp.relative_to(root).as_posix())

    manifest = {
        "generator": "utils/synth/gen_sram_blackbox.py",
        "note": "DC 宏视图：模块名/端口与 wrapper 逐位一致，体为 (* blackbox *)；"
                "面积/时序取 sram_inventory.json 的宏数据。",
        "count": len(recs),
        "total_size_bits": sum(int(r["size_bits"] or 0) for r in recs),
        "arrays": recs,
    }
    (od / MANIFEST).write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    return paths, recs


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=str(ROOT), help="仓库根（默认脚本所在仓）")
    ap.add_argument("--out-dir", default=DEFAULT_OUT, help=f"输出目录（默认 {DEFAULT_OUT}）")
    ap.add_argument("--check", action="store_true", help="只校验已生成文件是否与源一致")
    ap.add_argument("--list", action="store_true", help="打印阵列清单（模块名 + 宏数据）")
    args = ap.parse_args(argv)
    root = Path(args.root).resolve()

    if args.list:
        recs, errs = collect_arrays(root)
        for e in errs:
            print(f"gen_sram_blackbox: {e}", file=sys.stderr)
        for r in recs:
            print("{id:20s} {module:34s} {depth:>6}x{width:<4} banks={banks} "
                  "r{rp}/w{wp} rdlat={rdlat} bits={size_bits}".format(
                      id=r["id"], module=r["module"], depth=r["depth"], width=r["width"],
                      banks=r["banks"], rp=r["rd_ports"], wp=r["wr_ports"],
                      rdlat=r["rdlat"], size_bits=r["size_bits"]))
        return 1 if errs else 0

    if args.check:
        # 漂移门必须**只读**：旧实现先调 generate() 把文件全部重写，再与自己刚写的内容
        # 比较 ⇒ bad/stale 恒空，`--check` 永远 OK（2026-12-08 实测：篡改一个生成件后
        # 仍 rc=0，而且顺手把篡改修掉 ⇒「过了」与「没查过」不可区分）。
        recs, errs = collect_arrays(root)
        if errs:
            print(f"gen_sram_blackbox: {'; '.join(errs)}", file=sys.stderr)
            return 2
        od = root / args.out_dir
        bad: List[str] = []
        missing: List[str] = []
        for r in recs:
            fp = od / f"{r['module']}.sv"
            if not fp.is_file():
                missing.append(fp.relative_to(root).as_posix())
                continue
            src = (root / r["source"]).read_text(encoding="utf-8")
            want = render_module(r, extract_module_header(src, r["module"]))
            if fp.read_text(encoding="utf-8") != want:
                bad.append(r["module"])
        if bad or missing:
            print(f"gen_sram_blackbox: DRIFT {bad + missing}", file=sys.stderr)
            return 1
        print(f"gen_sram_blackbox: {args.out_dir} OK ({len(recs)} arrays)")
        return 0

    try:
        paths, recs = generate(root, args.out_dir)
    except ValueError as e:
        print(f"gen_sram_blackbox: {e}", file=sys.stderr)
        return 2
    print(f"gen_sram_blackbox: wrote {len(paths)} arrays -> {args.out_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
