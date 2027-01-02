#!/usr/bin/env python3
"""gen_filelist.py — OPENPIF DC 综合文件清单唯一生成器。

背景（ledger I-44 / I-48）：
  * I-44：`rtl/mem/filelists/synth.f` 由 `utils/gen_sram.py` 生成，列的是 `_bb`
    wrapper；而层次里实例化的是**不带 _bb** 的 wrapper（`openpif_sram_l1d_data`
    等），直接喂 DC 会得到一堆未解析黑盒。DC 视图必须用非 bb wrapper +
    `utils/synth/openpif_sram_model_stub.sv` 黑盒桩。
  * I-48：手抄的 `synth/<top>/filelist/<top>.f` 快照会漂移（曾漏 `rtl/mmu/
    openpif_sysmap.sv`、`rtl/l2/openpif_l2_nc.sv`）。本脚本是唯一来源，
    `utils/dc_synth.sh` 与仓库快照都由它生成，`--check` 可做漂移门。

生成规则：
  1) `rtl/common/openpif_params_pkg.sv`、`rtl/common/openpif_types_pkg.sv` 最先；
  2) 其余 `rtl/**/*_pkg.sv` 按路径排序（DC analyze 按文件序解析 import）；
  3) `utils/synth/openpif_sram_model_stub.sv`（`(* blackbox *)` 端口桩，
     替代行为模型 `rtl/mem/openpif_sram_model.sv`）；
  4) SRAM 阵列视图（`--sram-view`，默认 blackbox=阵列整体 dummy 宏；flop 仅用于存储器内部时序验证）：
       blackbox → `logs/synth/sram_blackbox/<module>.sv`（每阵列整颗宏，I-71）；
       flop     → `rtl/mem/*.sv` 的非 `_bb` wrapper，按路径排序；
  5) 其余 `rtl/**/*.sv`，按路径排序。

排除：`rtl/mem/openpif_sram_model.sv`（行为阵列，会推断出上百万触发器）、
`rtl/mem/openpif_sram_bb.sv` 与 `rtl/mem/*_bb.sv`（生成器 vendor 视图，
层次里没有实例化）。

用法：
  python3 utils/synth/gen_filelist.py --out logs/synth/.../filelist.f
  python3 utils/synth/gen_filelist.py --out F --snapshot synth/openpif_core_top/filelist/openpif_core_top.f
  python3 utils/synth/gen_filelist.py --check synth/openpif_core_top/filelist/openpif_core_top.f
  python3 utils/synth/gen_filelist.py --out -            # 打到 stdout
  python3 utils/synth/gen_filelist.py --sram-view flop    # 回退：用 rtl/mem wrapper（I-71 前视图）

SRAM 视图（ledger I-71）：
  * `--sram-view blackbox`（默认）：38 个阵列整体黑盒——文件表列
    `logs/synth/sram_blackbox/<module>.sv`（由 `utils/synth/gen_sram_blackbox.py`
    从 wrapper 原样截取 module 头 + `(* blackbox *)`），不再列 `rtl/mem/` 的阵列
    wrapper。DC 因此把每个阵列当宏（内部 mux/parity 不优化），面积/时序按
    `rtl/mem/sram_inventory.json` 的宏数据单列。
  * `--sram-view flop`（仅专项验证）：列 `rtl/mem/*.sv` 非 `_bb` wrapper（壳层保留）。

路径一律 repo-relative；DC 端 `utils/dc_synth.sh` 以 `../../src/<path>` 前缀
喂给 analyze（`src/` 是远端同步根，`logs/synth/sram_blackbox/` 也同步过去）。
"""
import argparse
import importlib.util
import sys
from pathlib import Path
from typing import List, Optional, Tuple

ROOT = Path(__file__).resolve().parents[2]

HEAD_PKGS = [
    "rtl/common/openpif_params_pkg.sv",
    "rtl/common/openpif_types_pkg.sv",
]
SRAM_STUB = "utils/synth/openpif_sram_model_stub.sv"
SRAM_BBX_DIR = "logs/synth/sram_blackbox"
EXCLUDE = {
    "rtl/mem/openpif_sram_model.sv",
    "rtl/mem/openpif_sram_bb.sv",
}
# rtl/debug/** 默认不进综合清单：DM/DTM 是独立顶（openpif_dbg_top），未被 openpif_core_top
# 例化，进去只会拖 analyze 时间。等 core 侧 halt/GPR/PB 通路接上后，用 --include-debug 纳入。
EXCLUDE_PREFIX = ("rtl/debug/",)
INCLUDE_DEBUG = "--include-debug" in sys.argv
# 生成物不得进文件表：utils/synth/gen_block_wrapper.py 产出的 `openpif_sf_wrap_*.sv` 是
# 「同参 wrapper」（AUTO-GENERATED，未 tracked，落在 rtl/<dir>/ 下）。把它收进文件表会让
# 同一 commit 在不同工作站得到不同文件表（干净 checkout 少这几条）⇒ `--check` 永远红。
# 块的 wrapper 走 `dc_synth --stage blocks --blocks <dir>:openpif_sf_wrap_<top>` 单独编，
# 不作为顶层文件表的一部分（见 utils/synth/synth_flow.sh 的块 ddc 解析）。
GENERATED_NAME_PREFIX = ("openpif_sf_wrap_",)
# 历史上漏过、必须出现在文件表里的模块（I-48）。缺失即报错，防止再次漂移。
REQUIRED = [
    "rtl/core/openpif_core_top.sv",
    "rtl/mmu/openpif_sysmap.sv",
    "rtl/l2/openpif_l2_nc.sv",
]

HDR = """\
# {top} DC 综合文件清单 —— 由 utils/synth/gen_filelist.py 生成，勿手改。
# 生成命令: python3 utils/synth/gen_filelist.py --out <file> [--sram-view blackbox|flop] [--snapshot <path>]
# 视图: {view_note}
# 路径基准: repo 根（DC 侧以 ../../src/<path> 解析）。
"""


VIEW_NOTE = {
    "blackbox": "SRAM 阵列整体黑盒（logs/synth/sram_blackbox/*.sv，(* blackbox *)）+ "
                "utils/synth/openpif_sram_model_stub.sv 桩；无 rtl/mem 阵列 wrapper。",
    "flop": "非 _bb SRAM wrapper（rtl/mem/*.sv）+ "
            "utils/synth/openpif_sram_model_stub.sv 黑盒桩（I-71 前视图）。",
}


def _bbx():
    """按路径加载同目录 gen_sram_blackbox.py（避免依赖 sys.path/cwd）。"""
    fp = Path(__file__).resolve().with_name("gen_sram_blackbox.py")
    if not fp.is_file():
        raise FileNotFoundError(fp)
    spec = importlib.util.spec_from_file_location("gen_sram_blackbox", fp)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)  # type: ignore[union-attr]
    return mod


def collect(view: str = "flop", exclude_dirs: Optional[List[str]] = None,
            exclude_files: Optional[List[str]] = None) -> Tuple[List[str], List[str]]:
    """返回 (文件表, 错误列表)。view: flop（默认，与 dc_synth 默认一致）| blackbox。

    exclude_dirs: 目录名列表（rtl/ 下一级，如 l2/lsu/fetch）。bottom-up 顶层只编 glue 时
    block 由 read_ddc 提供，其 RTL 不得进文件表（否则 elaborate 会重建 GTECH 版设计并
    遮住 ddc 版本，UIO-92）。被排除目录里的 REQUIRED 文件不再要求存在。
    """
    errs = []  # type: List[str]
    rtl = ROOT / "rtl"
    if not rtl.is_dir():
        return [], [f"gen_filelist: missing {rtl}"]

    all_sv = sorted(
        p.relative_to(ROOT).as_posix() for p in rtl.rglob("*.sv") if p.is_file()
    )
    if not INCLUDE_DEBUG:
        all_sv = [f for f in all_sv if not f.startswith(EXCLUDE_PREFIX)]
    _gen = [f for f in all_sv if Path(f).name.startswith(GENERATED_NAME_PREFIX)]
    if _gen:
        all_sv = [f for f in all_sv if f not in set(_gen)]
    excl = [d.strip().strip("/") for d in (exclude_dirs or []) if d.strip().strip("/")]
    excl_prefix = tuple(f"rtl/{d}/" for d in excl)
    if excl_prefix:
        all_sv = [f for f in all_sv if not f.startswith(excl_prefix)]
    exf = {f.strip() for f in (exclude_files or []) if f.strip()}
    if exf:
        all_sv = [f for f in all_sv if f not in exf]

    pkgs = [f for f in all_sv if f.endswith("_pkg.sv") and f not in HEAD_PKGS]
    flop_mem = [
        f
        for f in all_sv
        if f.startswith("rtl/mem/")
        and not f.endswith("_bb.sv")
        and f not in EXCLUDE
    ]
    rest = [
        f
        for f in all_sv
        if f not in HEAD_PKGS
        and not f.endswith("_pkg.sv")
        and not f.startswith("rtl/mem/")
    ]

    if view == "blackbox":
        try:
            mem, _recs = _bbx().generate(ROOT, SRAM_BBX_DIR)
        except (ValueError, FileNotFoundError) as e:
            return [], [f"gen_filelist: sram blackbox view failed: {e}"]
    else:
        mem = flop_mem

    out = []  # type: List[str]
    for f in HEAD_PKGS:
        if not (ROOT / f).is_file():
            errs.append(f"gen_filelist: missing {f}")
        out.append(f)
    out += pkgs
    if not (ROOT / SRAM_STUB).is_file():
        errs.append(f"gen_filelist: missing {SRAM_STUB}")
    out.append(SRAM_STUB)
    out += mem
    out += rest

    # 去重（防御性；正常不会命中）
    seen = set()  # type: set
    dup = []  # type: List[str]
    for f in out:
        if f in seen:
            dup.append(f)
        seen.add(f)
    if dup:
        errs.append(f"gen_filelist: duplicate entries {dup}")

    for f in REQUIRED:
        if f.startswith(excl_prefix):
            continue
        if f not in out:
            errs.append(f"gen_filelist: required module missing from filelist: {f}")

    return out, errs


def render(files, top, view="blackbox"):
    head = HDR.format(top=top, view_note=VIEW_NOTE[view])
    return head + "\n".join(files) + "\n"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--out", help="输出文件表路径（'-' = stdout）")
    ap.add_argument("--snapshot", help="同时写入仓库快照（例 synth/<top>/filelist/<top>.f）")
    ap.add_argument("--check", metavar="PATH", help="与给定快照比较，漂移则 rc=1")
    ap.add_argument("--top", default="openpif_core_top")
    ap.add_argument("--include-debug", action="store_true",
                    help="把 rtl/debug/**（独立顶 openpif_dbg_top 的 DTM/DMI/DM）纳入文件表；"
                         "仿真 TB 例化调试壳时必须打开")
    ap.add_argument("--sram-view", choices=["blackbox", "flop"], default="blackbox",
                    help="SRAM 文件表视图：flop（默认，rtl/mem wrapper + 黑盒桩，与 "
                         "utils/dc_synth.sh 的 SRAM_VIEW 默认一致）| blackbox（阵列整体 dummy 宏，默认）")
    ap.add_argument("--exclude-file", action="append", default=[], metavar="PATH",
                    help="排除单个 repo-relative 文件（可重复/逗号分隔）；bottom-up 只去掉块 top "
                         "源文件，块内私有目保留（顶层 glue 模块可能同目录）")
    ap.add_argument("--extra-file", action="append", default=[], metavar="PATH",
                    help="额外追加 repo-relative 源文件（可重复/逗号分隔）。bottom-up 同参 wrapper "
                         "用：wrapper MUST NOT 写进 rtl/（否则被 rtl/** 的 glob 收进所有人的文件表，"
                         "2026-12-08 实测全树 VER-294），由调用方显式传入并同步到远端 src/ 同路径")
    ap.add_argument("--exclude-dir", action="append", default=[], metavar="DIR",
                    help="排除 rtl/<DIR>/**（可重复或逗号分隔）；bottom-up 顶层 glue-only 用，"
                         "如 --exclude-dir l2,fetch,rename")
    args = ap.parse_args(argv)
    excl = []
    for chunk in args.exclude_dir:
        excl += [x for x in chunk.replace(" ", ",").split(",") if x]
    exfl = []
    for chunk in args.exclude_file:
        exfl += [x for x in chunk.replace(" ", ",").split(",") if x]
    extra = []
    for chunk in args.extra_file:
        extra += [x for x in chunk.replace(" ", ",").split(",") if x]

    if not (args.out or args.snapshot or args.check):
        ap.error("need at least one of --out / --snapshot / --check")

    files, errs = collect(args.sram_view, excl, exfl)
    for x in extra:                      # 追加在包序之后：wrapper 只依赖 *_pkg
        x = x[2:] if x.startswith("./") else x
        if not Path(x).is_file():
            errs.append(f"gen_filelist: --extra-file missing: {x}")
        elif x not in files:
            files.append(x)
    if errs:
        for e in errs:
            print(e, file=sys.stderr)
        return 2
    text = render(files, args.top, args.sram_view)

    rc = 0
    if args.check:
        p = Path(args.check)
        if not p.is_file():
            print(f"gen_filelist: snapshot missing: {args.check}", file=sys.stderr)
            return 1
        want = p.read_text(encoding="utf-8")
        if want != text:
            exp = want.splitlines()
            got = text.splitlines()
            extra = [l for l in got if l not in exp]
            missing = [l for l in exp if l not in got]
            print(f"gen_filelist: DRIFT in {args.check}", file=sys.stderr)
            for l in missing[:20]:
                print(f"  missing: {l}", file=sys.stderr)
            for l in extra[:20]:
                print(f"  extra:   {l}", file=sys.stderr)
            rc = 1
        else:
            print(f"gen_filelist: {args.check} OK ({len(files)} files)")

    if args.out == "-":
        sys.stdout.write(text)
    elif args.out:
        p = Path(args.out)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
        print(f"gen_filelist: wrote {args.out} ({len(files)} files)")

    if args.snapshot:
        p = Path(args.snapshot)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
        print(f"gen_filelist: snapshot {args.snapshot} ({len(files)} files)")

    return rc


if __name__ == "__main__":
    sys.exit(main())
