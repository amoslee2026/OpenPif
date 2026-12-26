#!/usr/bin/env python3
"""gen_sram.py — 按 rtl/mem/sram_inventory.json 生成 SRAM 双视图与文件清单。

设计契约（双视图，DC 与仿真永不混用）
    sim 视图    rtl/mem/openpif_sram_model.sv + rtl/mem/openpif_sram_<array>.sv
                功能模型：允许 initial / X 初值 / $error 断言；给 Verilator / VCS。
    synth 视图  rtl/mem/openpif_sram_<array>_bb.sv
                每阵列一个 `(* blackbox *)` 端口壳：零存储、零逻辑、无 initial/X；
                端口表与参数表从同阵列 sim wrapper 的 module 头**原样**截取（逐位一致），
                面积/时序取 sram_inventory.json 的宏数据或工艺库 Liberty。
                参考模型 rtl/mem/openpif_sram_bb.sv（参数化宏的端口/参数口径）不进 filelist。
    两个视图由同一模板 + 同一清单行生成，端口顺序/参数默认值因此不会漂移。

背景
    `spec/ip/logic_implementation_guideline.md` §6 要求 wrapper 的几何/端口/延迟/掩码/校验
    参数来自 `rtl/mem/sram_inventory.json`。本脚本把该规则变成可执行门，并生成
    `rtl/mem/filelists/{sim,synth}.f`。

用法
    python3 utils/gen_sram.py            # 生成全部视图 + 文件清单（幂等）
    python3 utils/gen_sram.py --check    # 漂移/互斥/禁用 token 检查（CI 门）
    python3 utils/gen_sram.py --list     # 列出清单行与目标文件
    bash utils/gen_sram.sh [--check]

--check 的判定（任一失败 → 退出码 1）
    1. 生成结果与磁盘不一致（漂移）；
    2. sim.f 与 synth.f 有交集；
    3. 任一列出的文件不存在；
    4. synth.f 中的源文件出现 `initial` / `$readmemh` / `$display`。

退出码：0 成功/无漂移，1 检查失败，2 清单或模板不可用。
"""

import argparse
import importlib.util
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
INV = ROOT / "rtl" / "mem" / "sram_inventory.json"
MEM_DIR = ROOT / "rtl" / "mem"
TPL_DIR = MEM_DIR / "tmpl"
FL_DIR = MEM_DIR / "filelists"
MODEL_TPL = TPL_DIR / "openpif_sram_model.sv.tpl"
MODEL_OUT = MEM_DIR / "openpif_sram_model.sv"
BB_OUT = MEM_DIR / "openpif_sram_bb.sv"
SIM_F = FL_DIR / "sim.f"
SYNTH_F = FL_DIR / "synth.f"

BANNER_SIM = """// ---------------------------------------------------------------------------
// 本文件由 utils/gen_sram.py 从 rtl/mem/sram_inventory.json 生成，请勿手改。
// 视图: sim（功能模型；允许 initial/X；给 Verilator/VCS，DC 不得读）
//   重新生成: python3 utils/gen_sram.py      漂移检查: python3 utils/gen_sram.py --check
// ---------------------------------------------------------------------------"""

BANNER_BB = """// ---------------------------------------------------------------------------
// 本文件由 utils/gen_sram.py 从 rtl/mem/sram_inventory.json 生成，请勿手改。
// 视图: 宏的端口/参数参考模型（vendor 宏替换时按本文件的端口/参数口径接宏）。
//   不是 blackbox，**不进任何 filelist**：DC 文件表只列每阵列的
//   `(* blackbox *)` 端口壳 rtl/mem/openpif_sram_<array>_bb.sv（见 synth.f）。
//   重新生成: python3 utils/gen_sram.py      漂移检查: python3 utils/gen_sram.py --check
// ---------------------------------------------------------------------------"""

BANNER_BB_WRAP = """// ---------------------------------------------------------------------------
// 本文件由 utils/gen_sram.py 从 rtl/mem/sram_inventory.json 生成，请勿手改。
// 视图: synth（`(* blackbox *)` 端口壳：零存储、零逻辑、无初值块/无 X）
//   端口表与参数表从 {sim} 的 module 头原样截取，逐位一致；
//   面积/`clk→data` 同步读弧由工艺库宏的 Liberty 提供。
//   与 utils/synth/gen_sram_blackbox.py 生成到 logs/synth/sram_blackbox/{mod}.sv 的
//   同名壳同源（module 头 + `(* blackbox *)`），区别只有这里模块名带 `_bb` 后缀。
//   重新生成: python3 utils/gen_sram.py      漂移检查: python3 utils/gen_sram.py --check
// 注意: 用 (* blackbox *) 属性；MUST NOT 写 vendor pragma 注释（DC 报 VER-294）。
// ---------------------------------------------------------------------------"""

FL_SIM_HDR = ("# 仿真流程（Verilator / VCS）：功能模型视图，禁止 DC 读取。"
              "由 utils/gen_sram.py 生成。")
FL_SYNTH_HDR = ("# 综合流程（DC）：每阵列 `(* blackbox *)` 端口壳（零存储/零逻辑）。"
                "由 utils/gen_sram.py 生成。")

FORBIDDEN_SYNTH = ("initial", "$readmemh", "$display")

# 写旁路策略：只有文档要求「同拍写后读返回新值」的阵列才开。
#   bpu.md §5.1/§5.2/§5.3（uBTB flop 前递、FTB/TAGE 训练同址）。
# 清单行的 `wr_bypass` 优先于本表（PRF_INT/PRF_FP 在清单里显式置 0：PRF 必须读旧值，
# 同拍读-写同一 preg 返回旧值；IQ ready 位是寄存的，消费者至少晚一拍发射）。
WR_BYPASS = {"BPU_TAGE": 1, "BPU_BTB": 1}

# SIM 预置值：**全阵列 1'b1**，与仓库里冻结的生成物一致（2026-11-25 复核：
# `rtl/mem/openpif_sram_<array>.sv` 全部是 `.INIT_ZERO(1'b1)`，而本表此前把
# BPU_*/IQ_*/FL_*/ROB 等写成 0 ⇒ 生成链与产物长期不一致、`gen_sram.py --check`
# 恒红。判据以**产物**为准：所有证据（i10 1,836,547 / 官方 18 PASS）都是在产物
# 上跑的，把表收敛到产物才不改变任何仿真语义。
#   · PRF_INT/PRF_FP 必须预置 0：复位后 RAT 的恒等映射让 `x_i → preg_i`，而这些
#     preg 从未被写过；VCS 下读到 X 会被随后的指令/`fsd` 写进栈（I-123）。
#   · 单口/多口 flop 阵列预置 0 只影响波形可读性，架构行为由 valid 位门控。
SIM_INIT_ZERO = {}   # 默认 1（= 冻结产物）；如需某阵列预置 X，在此显式写 0。


# 清单 `params_snapshot` 的运行时副本：`ports.r/w` 的符号引用按它解析。
# 由 main() 在 load_inventory() 之后填充；模块级是因为 param_lines/render_wrapper
# 的签名被既有调用点固定（只传 row/idx）。
SNAP = {}


def rel(p):
    try:
        return str(Path(p).resolve().relative_to(ROOT))
    except ValueError:
        return str(p)


def resolve_ports(row, snap):
    """把 `ports.r/w` 解析成整数。

    端口数可以写成立即数，也可以写成 `params_snapshot` 里的参数名（字符串）。
    宽度参数化的阵列（口数 = CORE_WIDTH）必须用符号引用：改参数后由
    `gen_sram.py` 重新生成 wrapper，`--check` 才可能保持绿。
    """
    ports = row.get("ports") or {}
    out = {}
    for k in ("r", "w"):
        v = ports.get(k, 1)
        if isinstance(v, str):
            if v not in snap:
                raise ValueError("sram_inventory.json: %s.ports.%s 引用了未定义的参数 %r"
                                 "（params_snapshot 里没有）" % (row.get("id"), k, v))
            v = snap[v]
        out[k] = int(v)
    return out


def load_inventory():
    data = json.loads(INV.read_text(encoding="utf-8"))
    rows = data.get("memories")
    if not isinstance(rows, list) or not rows:
        raise ValueError("sram_inventory.json: memories 为空或不是数组")
    for r in rows:
        for key in ("id", "rtl_module", "file", "depth_per_bank", "width",
                    "write_mask_granularity_bits", "rdlat", "ports", "check"):
            if key not in r:
                raise ValueError("sram_inventory.json: %s 缺少字段 %s" % (r.get("id"), key))
    return data


def param_lines(row, idx):
    """第 idx 个模型实例的参数块（数值全部来自清单行）。"""
    c = row.get("check") or {}
    mode = {"none": 0, "parity": 1, "sec-ded": 2}.get(c.get("kind"), 0)
    width = int(row["width"])
    mask = int(row["write_mask_granularity_bits"])
    chk_gran = int(c.get("gran_bits") or 32)
    ext_chk = int(c.get("bits_per_word") or 0)
    if mode == 0:
        chk_gran, ext_chk = 32, 0
    if mode != 2:
        ext_chk = 0
    sub = row.get("sub_arrays") or []
    if sub:
        s = sub[idx] if idx < len(sub) else sub[-1]
        width = int(s["width"])
        mask = width
        chk_gran = width
        ext_chk = int(s["check_bits"])
        mode = 2 if ext_chk else 0
    return [
        ".DEPTH    (%d)," % int(row["depth_per_bank"]),
        ".WIDTH    (%d)," % width,
        ".RD_PORTS (%d)," % resolve_ports(row, SNAP)["r"],
        ".WR_PORTS (%d)," % resolve_ports(row, SNAP)["w"],
        ".RDLAT    (%d)," % int(row["rdlat"]),
        ".MASK_GRAN(%d)," % mask,
        ".CHK_MODE (%d)," % mode,
        ".CHK_GRAN (%d)," % chk_gran,
        ".EXT_CHK_W(%d)," % ext_chk,
        ".WR_BYPASS(1'b%d)," % int(row.get("wr_bypass", WR_BYPASS.get(row["id"], 0))),
        ".INIT_ZERO(1'b%d)" % SIM_INIT_ZERO.get(row["id"], 1),
    ]


def strip_sim_only(text):
    """从模型模板去掉仿真专用块：`ifdef SIM ... `endif 与 translate_off 断言块。"""
    text = re.sub(r"(?ms)^[ \t]*//[^\n]*仿真预置[^\n]*\n(?:[ \t]*//[^\n]*\n)*?[ \t]*`ifdef SIM[^\n]*\n.*?^[ \t]*`endif[^\n]*\n", "", text)
    text = re.sub(r"(?ms)^[ \t]*`ifdef SIM[^\n]*\n.*?^[ \t]*`endif[^\n]*\n", "", text)
    text = re.sub(r"(?ms)^[ \t]*//[^\n]*translate_off[^\n]*\n.*?^[ \t]*//[^\n]*translate_on[^\n]*\n",
                  "", text)
    text = re.sub(r"\n{3,}", "\n\n", text)
    return text


def render_model():
    if not MODEL_TPL.is_file():
        raise ValueError("找不到模型模板 %s" % rel(MODEL_TPL))
    tpl = MODEL_TPL.read_text(encoding="utf-8")
    sim = tpl.replace("// @@GENERATED_BANNER@@", BANNER_SIM)
    bb_src = strip_sim_only(tpl).replace("// @@GENERATED_BANNER@@", BANNER_BB)
    bb_src = bb_src.replace("module openpif_sram_model #(", "module openpif_sram_bb #(")
    bb_src = bb_src.replace("OPENPIF_SRAM_MODEL_SV", "OPENPIF_SRAM_BB_SV")
    bb_src = bb_src.replace("openpif_sram_model.sv —", "openpif_sram_bb.sv —")
    bb_src = bb_src.replace("openpif_sram_model:", "openpif_sram_bb:")
    return sim, bb_src


def render_wrapper(row):
    tpl_path = TPL_DIR / ("wrap_%s.sv.tpl" % row["id"].lower())
    if not tpl_path.is_file():
        raise ValueError("%s: 找不到模板 %s" % (row["id"], rel(tpl_path)))
    tpl = tpl_path.read_text(encoding="utf-8")
    n_inst = tpl.count("%(params_")
    subs = {}
    # 端口向量宽度也由清单行派生：模板里写 `[%(rd_msb)s:0]` / `[%(wr_msb)s:0]`，
    # 改 `ports.r/w` 时不再需要手改模板（曾经把 PRF_INT 改成 16 读口而模板仍是
    # `[13:0]`，Verilator 静默截断连接 ⇒ 第 15/16 个读口恒读 0）。
    resolved = resolve_ports(row, SNAP)
    r_ports = int(resolved["r"] or 1)
    w_ports = int(resolved["w"] or 1)
    subs["rd_msb"]    = str(r_ports - 1)
    subs["wr_msb"]    = str(w_ports - 1)
    subs["rd_n"]      = str(r_ports)
    # RAT 类阵列：`ports.r` 是**总**读口数（外部源读口 + 32 个固定地址 tap）。
    # 外部口数 = r - tap_reads；模板用 `%(rd_ext_msb)s` 声明外部端口、
    # `%(rd_msb)s` 声明合并后的整向量、`%(rd_ext_n)s` 做 tap 拼接的偏移。
    tap = int(row.get("tap_reads") or 0)
    subs["rd_ext_msb"] = str(max(0, r_ports - tap - 1))
    subs["rd_ext_n"]   = str(max(0, r_ports - tap))
    subs["wr_n"]      = str(w_ports)
    subs["rd_groups"] = str(r_ports // 2)
    # I-178：**地址位宽由深度派生**（此前模板写死 `[5:0]`，把 depth_per_bank 改成
    # 128 后第 7 位被端口截掉 ⇒ 每 64 项别名一次、读到别的块）。模板里写
    # `[%(addr_msb)s:0]`，改清单的 depth_per_bank 就不再需要手改模板。
    dpb = int(row["depth_per_bank"])
    subs["addr_msb"] = str(max(0, (dpb - 1).bit_length() - 1))
    subs["addr_n"]   = str(max(1, (dpb - 1).bit_length()))
    # 项宽同样派生：`[%(w_msb)s:0]`（改清单 width 时模板不再写死 72/…）。
    subs["w_msb"]    = str(int(row["width"]) - 1)
    # 写掩码 / 外部校验位宽同样派生：2026-11 起 L1D_DATA 是 512 项 × 1024 bit
    # （整组 8 way 并行读出），掩码 128 位、校验 224 位；写死会静默截断。
    subs["mask_msb"] = str(max(0, int(row["width"]) //
                                  int(row["write_mask_granularity_bits"]) - 1))
    subs["chk_msb"]  = str(max(0, int((row.get("check") or {}).get("bits_per_word") or 0) - 1))
    # 位宽/校验位宽的**数值**（需要做 `WAY_PAR*W` 这类算术时用）
    subs["w_n"]      = str(int(row["width"]))
    subs["chk_n"]    = str(max(0, int((row.get("check") or {}).get("bits_per_word") or 0)))
    # 深度与读延迟的**数值**：自包含的阵列模型（如 LSU_LQ 的宏语义模型）在模板里
    # 用 `%(depth)s` / `%(rdlat)s` 声明存储与同步读档位，避免数值在模板里手抄。
    subs["depth"]    = str(dpb)
    subs["rdlat"]    = str(int(row["rdlat"]))
    for idx in range(n_inst):
        subs["params_%d" % idx] = "\n".join("        " + ln
                                            for ln in param_lines(row, idx))
    try:
        sim = tpl % subs
    except KeyError as exc:
        raise ValueError("%s: 模板占位符未提供 %s" % (row["id"], exc))
    return sim, render_blackbox_shell(row, sim)


def _bbx():
    """按路径加载 utils/synth/gen_sram_blackbox.py（复用 module 头截取逻辑）。"""
    fp = Path(__file__).resolve().parent / "synth" / "gen_sram_blackbox.py"
    if not fp.is_file():
        raise ValueError("找不到 module 头截取器 %s" % rel(fp))
    spec = importlib.util.spec_from_file_location("gen_sram_blackbox", fp)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)  # type: ignore[union-attr]
    return mod


def render_blackbox_shell(row, sim_src):
    """synth 视图：把 sim wrapper 的 module 头（含参数表/端口内注释）原样截出来，
    套上 `(* blackbox *)` 空体。端口/参数与 sim 视图逐位一致，防止两份文件漂移；
    DC 的宏面积/时序不来自本文件（清单宏数据或 Liberty）。
    """
    mod = row["rtl_module"]
    header = _bbx().extract_module_header(sim_src, mod)
    bb_mod = mod + "_bb"
    header = re.sub(r"(?m)^([ \t]*module[ \t]+)" + re.escape(mod) + r"\b",
                    lambda m: m.group(1) + bb_mod, header, count=1)
    return (BANNER_BB_WRAP.format(sim=row["file"], mod=mod, module=bb_mod)
            + "\n(* blackbox *)\n"
            + header
            + "\n  // 黑盒：无逻辑/无存储。面积与 clk→data 同步读弧取宏数据（Liberty）。\n"
            + "endmodule\n")


def build_outputs(inv):
    sim_model, bb_model = render_model()
    sim_files = [MODEL_OUT]
    # synth.f 只列 `(* blackbox *)` 端口壳（guideline §6：综合 filelist 只含 blackbox
    # 视图）。`openpif_sram_bb.sv` 是参数化宏的端口/参数参考模型，仍生成供 vendor
    # 宏对接与 stub 端口比对，但**不进 filelist**（否则 DC 会去推断它的 flop 阵列）。
    synth_files = []
    outs = [(MODEL_OUT, sim_model), (BB_OUT, bb_model)]
    ids = set()
    for row in inv["memories"]:
        ids.add(row["id"])
        sim, bb = render_wrapper(row)
        path_sim = ROOT / row["file"]
        path_bb = path_sim.with_name(path_sim.stem + "_bb.sv")
        outs.append((path_sim, sim))
        outs.append((path_bb, bb))
        sim_files.append(path_sim)
        synth_files.append(path_bb)

    tpls = set(p.name for p in TPL_DIR.glob("wrap_*.sv.tpl"))
    expect = set("wrap_%s.sv.tpl" % i.lower() for i in ids)
    extra = sorted(tpls - expect)
    if extra:
        raise ValueError("存在没有清单行的模板: %s" % ", ".join(extra))

    # 文件清单：只写相对仓库根的路径，工具从仓库根运行。
    sim_f = FL_SIM_HDR + "\n" + "\n".join(rel(p) for p in sim_files) + "\n"
    synth_f = FL_SYNTH_HDR + "\n" + "\n".join(rel(p) for p in synth_files) + "\n"
    outs.append((SIM_F, sim_f))
    outs.append((SYNTH_F, synth_f))
    return outs


def parse_filelist(path):
    files = []
    for ln in Path(path).read_text(encoding="utf-8").splitlines():
        s = ln.strip()
        if not s or s.startswith("#") or s.startswith("//"):
            continue
        if s.startswith("+"):
            continue
        files.append(s)
    return files


def check_filelists():
    """互斥 / 存在性 / synth 禁用 token 检查。返回错误列表。"""
    errors = []
    for p in (SIM_F, SYNTH_F):
        if not p.is_file():
            errors.append("缺少文件清单 %s" % rel(p))
    if errors:
        return errors

    sim = parse_filelist(SIM_F)
    synth = parse_filelist(SYNTH_F)
    both = sorted(set(sim) & set(synth))
    for f in both:
        errors.append("%s 同时出现在 sim.f 与 synth.f" % f)
    for f in sim + synth:
        if not (ROOT / f).is_file():
            errors.append("%s: 清单中的文件不存在" % f)
    for f in synth:
        p = ROOT / f
        if not p.is_file():
            continue
        body = p.read_text(encoding="utf-8")
        # 注释里的说明文字不算：先剥掉行注释再查 token。
        code = re.sub(r"//[^\n]*", "", body)
        for tok in FORBIDDEN_SYNTH:
            if re.search(r"\b" + re.escape(tok), code):
                errors.append("%s: synth.f 中不允许出现 %s" % (f, tok))
        if "_bb" not in Path(f).stem:
            errors.append("%s: synth.f 包含非 _bb 文件" % f)
        # L3 回归门：synth 视图必须是 `(* blackbox *)` 端口壳。曾经 `_bb` 是 sim wrapper
        # 的逐字副本（体全在 `ifndef SYNTHESIS` 内）⇒ SYNTHESIS 下变成空体、输出全不驱动。
        if not re.search(r"\(\*\s*blackbox\s*\*\)", code):
            errors.append("%s: synth.f 的 wrapper 缺少 (* blackbox *)（应为端口壳）" % f)
    for f in sim:
        if "_bb" in Path(f).stem:
            errors.append("%s: sim.f 包含 _bb 文件" % f)
    return errors


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="按 sram_inventory.json 生成 SRAM 双视图与文件清单",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="示例：python3 utils/gen_sram.py --check")
    ap.add_argument("--check", action="store_true", help="只校验漂移与文件清单，不写文件")
    ap.add_argument("--list", action="store_true", help="列出清单行与目标文件")
    args = ap.parse_args(argv)

    try:
        inv = load_inventory()
        SNAP.clear()
        SNAP.update(inv.get("params_snapshot") or {})
        outputs = build_outputs(inv)
    except (OSError, ValueError) as exc:
        print("gen_sram: %s" % exc, file=sys.stderr)
        return 2

    if args.list:
        for row in inv["memories"]:
            print("%-10s %-28s %s (+ _bb.sv)" % (row["id"], row["rtl_module"], row["file"]))
        return 0

    drift = []
    for path, text in outputs:
        old = path.read_text(encoding="utf-8") if path.is_file() else None
        if old != text:
            drift.append(rel(path))
            if not args.check:
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text, encoding="utf-8")

    if args.check:
        errors = list(drift)
        if drift:
            errors = ["漂移(先运行 python3 utils/gen_sram.py): " + d for d in drift]
        errors += check_filelists()
        if errors:
            print("gen_sram --check: FAIL", file=sys.stderr)
            for e in errors:
                print("  " + e, file=sys.stderr)
            return 1
        sim_n = len(parse_filelist(SIM_F))
        syn_n = len(parse_filelist(SYNTH_F))
        print("gen_sram --check: OK  files=%d  sim.f=%d  synth.f=%d  交集=0  禁用token=0"
              % (len(outputs), sim_n, syn_n))
        return 0

    print("gen_sram: 写出 %d 个文件（%d 个有变化）" % (len(outputs), len(drift)))
    for d in drift:
        print("  " + d)
    sim_n = len(parse_filelist(SIM_F))
    syn_n = len(parse_filelist(SYNTH_F))
    print("gen_sram: sim.f=%d files  synth.f=%d files" % (sim_n, syn_n))
    return 0


if __name__ == "__main__":
    sys.exit(main())
