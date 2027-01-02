#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""gen_decode.py — 从 riscv-opcodes 生成 models/iss/internal/isa/tables_gen.go。

功能
----
1. 解析 riscv-opcodes 的 ``extensions/`` 文本格式（``name arg... MSB..LSB=VAL ...``），
   把每条指令的固定位换算成 ``Entry.Match`` / ``Entry.Mask``。
2. 按操作数名推断契约 ``Format``（见 ``iss_contract.md`` §2）。
3. 生成 ``models/iss/internal/isa/tables_gen.go``（归属 TOOLS），条目数/扩展分布/排除清单
   由 ``--stats`` 输出，记录进 ``设计计划文档 decode_gen（未随仓分发）``。
4. ``--reconcile`` 把生成结果与 ``spec/design/iss_matrix_isa.md`` 的 READY 集合逐项对账。

用法
----
    python3 models/iss/scripts/gen_decode.py                # 就地重新生成（幂等）
    python3 models/iss/scripts/gen_decode.py --check        # 只校验生成结果是否为最新（不写文件）
    python3 models/iss/scripts/gen_decode.py --stats        # 打印统计与对账结果
    python3 models/iss/scripts/gen_decode.py --opcodes DIR  # 指定 riscv-opcodes 仓库路径

约束
----
- 只生成 READY 集合中可由 riscv-opcodes 提供的扩展；RV64D/Q/H/S/Zc/加密扩展一律排除
  （A-17：D 指令一律非法指令；其余不在 I0 范围）。厂商扩展（XThead*）不在
  riscv-opcodes 中，由 XT 轨手写，本脚本只在对账报告中列出缺口。
- 输出不含时间戳，重复运行逐字节一致；``--check`` 用于 CI/回归。

@spec-ref riscv-opcodes extensions 格式；spec/design/iss_contract.md §2；spec/design/iss_matrix_isa.md
@agent-caution 生成文件里的指令名 = cpu 包执行器注册键，改名会破坏 handler 绑定。
"""

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Dict, List, Optional, Tuple

PROJECT_ROOT = Path(__file__).resolve().parents[2]
ISS_ROOT = PROJECT_ROOT / "iss"
DEFAULT_OPCODES = Path(os.environ.get("RISCV_OPCODES", ""))
OUT_PATH = ISS_ROOT / "internal/isa/tables_gen.go"
CORE_TABLE = ISS_ROOT / "internal/isa/tables_core.go"
CORE_CONST = ISS_ROOT / "internal/isa/const.go"
MATRIX_PATH = PROJECT_ROOT / "spec/design/iss_matrix_isa.md"

# ── 扩展选择表 ────────────────────────────────────────────────────────────────
# (riscv-opcodes 文件名, Entry.Ext 标签)。顺序即条目在同一位数下的稳定排序依据。
# 未列出的文件一律不生成，理由写进 设计计划文档 decode_gen（未随仓分发） 的排除清单。
EXTENSIONS = [  # type: List[Tuple[str, str]]
    # 基础整数
    ("rv_i", "I"),
    ("rv64_i", "I"),
    # M
    ("rv_m", "M"),
    ("rv64_m", "M"),
    # A
    ("rv_a", "A"),
    ("rv64_a", "A"),
    # F（单精度；D 已按 A-17 排除）
    ("rv_f", "F"),
    ("rv64_f", "F"),
    # C（16 位压缩；执行器只见展开后的 32 位）
    ("rv_c", "C"),
    ("rv64_c", "C"),
    # V（RVV 1.0）
    ("rv_v", "V"),
    # 特权相关指令编码
    ("rv_zicsr", "Zicsr"),
    ("rv_zifencei", "Zifencei"),
    # S 模式系统指令（sret/sfence.vma）与 M 模式 system（mret/wfi）：手写表已有，
    # 纳入仅为编码一致性交叉校验。
    ("rv_s", "S"),
    ("rv_system", "System"),
    # Zfh（半精度）：rv_zfhmin 提供 flh/fsh 与 half<->single 转换，
    # rv_zfh 提供半精度算术，rv64_zfh 提供 64 位整型转换。
    ("rv_zfhmin", "Zfh"),
    ("rv_zfh", "Zfh"),
    ("rv64_zfh", "Zfh"),
    # Zfa（额外浮点）：单精度在 rv_f_zfa，半精度在 rv_zfh_zfa。
    ("rv_f_zfa", "Zfa"),
    ("rv_zfh_zfa", "Zfa"),
    # 条件零扩展 / 等待保留集 / 位操作 B
    ("rv_zicond", "Zicond"),
    ("rv_zawrs", "Zawrs"),
    ("rv_zba", "Zba"),
    ("rv64_zba", "Zba"),
    ("rv_zbb", "Zbb"),
    ("rv64_zbb", "Zbb"),
    ("rv_zbc", "Zbc"),
    ("rv_zbkb", "Zbkb"),
    ("rv64_zbkb", "Zbkb"),
    # rv_zbkc 只含 $import rv_zbc::clmul/clmulh（编码相同），条目已由 rv_zbc 提供。
    ("rv_zbkx", "Zbkx"),
    ("rv_zbs", "Zbs"),
    ("rv64_zbs", "Zbs"),
    # Zicbom/Zicboz（cache-block 管理/清零）；cbo.zero 单独标 Zicboz。
    ("rv_zicbo", "Zicbom"),
]

# 单条指令的扩展标签覆盖（同一文件内跨子扩展）。
EXT_OVERRIDE = {
    "cbo.zero": "Zicboz",
}

# 明确排除的扩展文件（生成前再次校验，防止误加入选择表后漏删 D/Q/H）。
# 只做精确文件名匹配：rv_s（sret/sfence.vma）是 I0 范围内的 S 模式指令，必须放行。
FORBIDDEN_FILES = {
    "rv_d", "rv64_d", "rv_c_d", "rv_d_zfa", "rv_d_zfhmin",
    "rv_q", "rv64_q", "rv_q_zfa", "rv64_q_zfa", "rv_q_zfhmin", "rv64_q_zfhmin",
    "rv_h", "rv64_h", "rv_svinval", "rv_svinval_h", "rv_sdext", "rv_smrnmi", "rv_ssctr",
    "rv32_i", "rv32_c", "rv32_c_f", "rv32_zclsd", "rv32_zilsd", "rv32_zbb",
    "rv32_zbkb", "rv32_zbs", "rv32_zk", "rv32_zkn", "rv32_zknd", "rv32_zkne",
    "rv32_zknh", "rv32_zks", "rv32_zicntr", "rv32_d_zfa",
    "rv_zcb", "rv64_zcb", "rv_zcmp", "rv_zcmt", "rv_zcmop", "rv_zclsd", "rv_zilsd",
    "rv_c_zicfiss", "rv_c_zihintntl", "rv_zicfilp", "rv_zicfiss", "rv_zicntr",
    "rv_zfbfmin", "rv_zvfbfmin", "rv_zvfbfwma", "rv_zvbb", "rv_zvbc", "rv_zvkg",
    "rv_zvkn", "rv_zvkned", "rv_zvknha", "rv_zvknhb", "rv_zvks", "rv_zvksed",
    "rv_zvksh", "rv_zk", "rv64_zk", "rv_zkn", "rv64_zkn", "rv_zknd", "rv64_zknd",
    "rv_zkne", "rv64_zkne", "rv_zknh", "rv64_zknh", "rv_zks", "rv64_zks",
    "rv_zksed", "rv_zksh", "rv_v_aliases", "rv_zabha", "rv_zabha_zacas",
    "rv_zacas", "rv64_zacas", "rv_zalasr",
}

# 双精度（RV64D）指令名过滤器：A-17 要求 D 指令一律非法指令，故即便源里混入也必须剔除。
# 注意 ``lr.d``/``sc.d``/``amo*.d`` 是 RV64A 的 64 位整型原子指令，**不在**过滤范围。
DOUBLE_RE = re.compile(
    r"^(?:c\.)?fl(?:d|dsp|dsp)?$"
    r"|^(?:c\.)?fs(?:d|dsp)?$"
    r"|^f[a-z0-9_.]*\.d$"
    r"|^fcvtmod\.w\.d$"
    r"|^fmv\.[xd]\.d$"
    r"|^fclass\.d$"
)

# ── 行格式 ────────────────────────────────────────────────────────────────────
FIXED_RE = re.compile(r"^(\d+)(?:\.\.(\d+))?=(0[xX][0-9a-fA-F]+|0[bB][01]+|\d+)$")
EQUALITY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=[A-Za-z_][A-Za-z0-9_]*$")

FMT = {
    "None": "FmtNone",
    "R": "FmtR",
    "I": "FmtI",
    "IShift": "FmtIShift",
    "S": "FmtS",
    "B": "FmtB",
    "U": "FmtU",
    "J": "FmtJ",
    "R4": "FmtR4",
    "Fence": "FmtFence",
    "CSR": "FmtCSR",
    "Amo": "FmtAmo",
    "V": "FmtV",
    "VImm": "FmtVImm",
    "VSet": "FmtVSet",
    "VLoad": "FmtVLoad",
    "VStore": "FmtVStore",
    "VAMO": "FmtVAMO",
    "Custom": "FmtCustom",
}

# 向量主 opcode
OP_LOAD_FP = 0x07
OP_STORE_FP = 0x27
OP_VECTOR = 0x57


class DecodeError(RuntimeError):
    """源行无法按契约映射时抛出（宁可失败，不静默丢条目）。"""


def parse_fixed(tok):
    """解析 ``31..25=0x20`` / ``28=0`` 片段，返回 (msb, lsb, value)。"""
    m = FIXED_RE.match(tok)
    if not m:
        return None
    msb = int(m.group(1))
    lsb = int(m.group(2)) if m.group(2) is not None else msb
    val = int(m.group(3), 0)
    if msb < lsb or msb > 31:
        raise DecodeError(f"非法位域 {tok}")
    bits = msb - lsb + 1
    if val >= (1 << bits):
        raise DecodeError(f"值 {tok} 超出位宽 {bits}")
    return msb, lsb, val


def infer_format(name, args, match):
    """按操作数名与主 opcode 推断契约 Format。

    浮点特别处理：契约里只有 FmtR4 会填充 ``Insn.Rm``，因此所有带 ``rm`` 的
    浮点指令（fadd/fmul/fsqrt/fcvt/fround/...）统一用 FmtR4，保证执行器能拿到
    舍入模式；不带 rm 的浮点比较/传送/装载用 FmtR/FmtI/FmtS。
    """
    if name.startswith("c."):
        # 压缩条目只用于 16 位编码识别（执行前由 ExpandCompressed 展开为 32 位），
        # 契约没有定义压缩操作数布局，统一标 FmtCustom。
        return "Custom"

    opcode = match & 0x7F
    aset = set(args)

    # 向量：先按主 opcode 分流（opcode 决定 load/store/arith）。
    # 注意 0x07/0x27 与标量 flw/fsw、flh/fsh 共用主 opcode，靠 vd/vs3/nf 操作数区分。
    is_vec_ls = opcode in (OP_LOAD_FP, OP_STORE_FP) and (
        "vd" in aset or "vs3" in aset or "nf" in aset)
    if is_vec_ls or opcode == OP_VECTOR:
        if opcode == OP_LOAD_FP and is_vec_ls:
            return "VLoad"
        if opcode == OP_STORE_FP and is_vec_ls:
            return "VStore"
        # OP_VECTOR：vsetvli/vsetivli 带 zimm11/zimm10；vsetvl 需要 Rs2 读 AVL。
        if name == "vsetvl":
            return "V"
        if "zimm11" in aset or "zimm10" in aset:
            return "VSet"
        if "zimm5" in aset or "simm5" in aset:
            return "VImm"
        return "V"

    # 原子（aq/rl 是 RM 位域，不是操作数）。
    if "amoop" in aset or "aqrl" in aset or ("aq" in aset and "rl" in aset):
        return "Amo"

    # CSR 指令。
    if "csr" in aset:
        return "CSR"

    # fence / fence.i：fm/pred/succ 或名字自带。
    if name in ("fence", "fence.i") or "pred" in aset or "succ" in aset:
        return "Fence"

    # FMA：四操作数。
    if "rs3" in aset:
        return "R4"

    # 浮点带 rm 的指令（无 rs3）。
    if "rm" in aset:
        return "R4"

    # 跳转/分支/高位立即数/store。
    if "jimm20" in aset:
        return "J"
    if "bimm12hi" in aset:
        return "B"
    if "imm20" in aset:
        return "U"
    if "imm12hi" in aset or "imm12lo" in aset:
        return "S"

    # 移位立即数。
    if aset & {"shamtd", "shamtw", "shamtw4", "shamtq"}:
        return "IShift"

    # 常见剩余形态。
    if "imm12" in aset:
        return "I"
    if "rd" in aset and "rs2" in aset:
        return "R"
    if "rd" in aset or "rs1" in aset or "rt" in aset:
        return "I"
    return "None"


def parse_extension(path, ext_label):
    """解析一个扩展文件，返回 (entries, skipped)。

    每个 entry 为 dict：name/match/mask/fmt/ext/len。
    skipped 为 dict：pseudo / dup_name / dup_enc / double_fp / equality。
    """
    text = path.read_text(encoding="utf-8")
    entries = []  # type: List[dict]
    skipped = {"pseudo": 0, "dup_name": 0, "dup_enc": 0, "double_fp": 0, "equality": 0}  # type: Dict[str, int]
    for raw_line in text.splitlines():
        line = raw_line.split("#", 1)[0].strip()
        if not line:
            continue
        toks = line.split()
        head = toks[0]
        if head.startswith("$"):
            # $pseudo_op / $import：别名与跨文件引用，executor 注册键只认规范名。
            skipped["pseudo"] += 1
            continue
        name = head.lower()
        if name in EXT_OVERRIDE:
            label = EXT_OVERRIDE[name]
        else:
            label = ext_label

        mask = 0
        match = 0
        args: list[str] = []
        bad = False
        for tok in toks[1:]:
            fx = parse_fixed(tok)
            if fx is not None:
                msb, lsb, val = fx
                bitmask = ((1 << (msb - lsb + 1)) - 1) << lsb
                if mask & bitmask:
                    raise DecodeError(f"{path.name}: {name} 位域重叠于 {tok}")
                mask |= bitmask
                match |= (val << lsb) & bitmask
                continue
            if EQUALITY_RE.match(tok):
                # 操作数相等约束（如 rs2=rs1），只出现在伪指令里。
                bad = True
                continue
            args.append(tok)
        if bad:
            skipped["equality"] += 1
            continue

        nbytes = 2 if name.startswith("c.") else 4
        if mask & 0x3 != 0x3:
            raise DecodeError(f"{path.name}: {name} 未固定 bits1:0")
        if nbytes == 4:
            if match & 0x3 != 0x3:
                raise DecodeError(f"{path.name}: {name} 32 位编码的 bits1:0 必须为 0b11")
        else:
            # 压缩指令的 bits1:0 是象限号（0/1/2），不可能是 0b11（那是 32 位标志）。
            if match & 0x3 == 0x3:
                raise DecodeError(f"{path.name}: {name} 压缩编码的 bits1:0 不应为 0b11")
            if mask > 0xFFFF:
                raise DecodeError(f"{path.name}: {name} 16 位编码超出范围")

        if DOUBLE_RE.match(name):
            skipped["double_fp"] += 1
            continue

        if match & mask != match:
            # Entry 契约要求 Match & Mask == Match；否则 scan 永远不可能命中该条目。
            raise DecodeError(f"{path.name}: {name} 的 Match 含 Mask 之外的位")

        fmt = infer_format(name, args, match)
        entries.append({
            "name": name,
            "match": match,
            "mask": mask,
            "fmt": fmt,
            "ext": label,
            "len": nbytes,
            "src": path.name,
        })
    return entries, skipped


CORE_ENT_RE = re.compile(r'mkEnt\(\s*"([^"]+)"\s*,\s*([^,]+?)\s*,\s*([^,]+?)\s*,')
CORE_CONST_RE = re.compile(r"\b(\w+)\s+uint32\s*=\s*(0x[0-9a-fA-F]+|\d+)")


def _num(tok, consts):
    """把 mkEnt 的实参折算成整数：支持字面量与 isa 包内的 uint32 常量名。"""
    tok = tok.strip()
    try:
        return int(tok, 0)
    except ValueError:
        return consts.get(tok)


def load_core_entries(path, const_path=None):
    """从 tables_core.go 抽取手写条目 {name: (match, mask)}。

    用于两件事：① 生成表不再重复 coreEntries 已有的条目（scan 是线性扫描，重复即浪费）；
    ② 校验手写表与 riscv-opcodes 的编码是否一致（不一致说明其中一份写错了）。
    mask/match 实参多为常量名（MaskFunct3 等），故一并解析 const.go 的常量表；
    解析不出的条目只登记名字，跳过编码比对。
    """
    if not path.is_file():
        raise DecodeError(f"缺少手写表 {path}")
    consts = {}
    if const_path is not None and const_path.is_file():
        for m in CORE_CONST_RE.finditer(const_path.read_text(encoding="utf-8")):
            consts[m.group(1)] = int(m.group(2), 0)
    found = {}
    for m in CORE_ENT_RE.finditer(path.read_text(encoding="utf-8")):
        name = m.group(1)
        match = _num(m.group(2), consts)
        mask = _num(m.group(3), consts)
        found[name] = (match, mask) if match is not None and mask is not None else None
    if len(found) < 40:
        raise DecodeError(f"{path.name} 仅解析出 {len(found)} 条手写条目，mkEnt 格式可能已变化")
    return found


def collect(opcodes_dir, core_path=None):
    """汇总所有选中扩展的条目，做去重与排序。"""
    core = load_core_entries(core_path, CORE_CONST) if core_path else {}
    by_name = {}  # type: Dict[str, dict]
    by_enc = {}  # type: Dict[Tuple[int, int, int], str]
    skipped = {}  # type: Dict[str, int]
    per_file = {}  # type: Dict[str, int]
    src_seen = []  # type: List[str]

    for fname, label in EXTENSIONS:
        if fname in FORBIDDEN_FILES:
            raise DecodeError(f"扩展 {fname} 属于排除集合，不能出现在选择表中")
        path = opcodes_dir / "extensions" / fname
        if not path.is_file():
            raise DecodeError(f"缺少扩展文件 {path}")
        ents, sk = parse_extension(path, label)
        src_seen.append(fname)
        kept = 0
        for e in ents:
            key = (e["match"], e["mask"], e["len"])
            if e["name"] in by_name:
                skipped["dup_name"] = skipped.get("dup_name", 0) + 1
                continue
            if e["name"] in core:
                ce = core[e["name"]]
                if ce is not None and (ce[0] != e["match"] or ce[1] != e["mask"]):
                    raise DecodeError(
                        "tables_core.go 与 riscv-opcodes 编码不一致：%s core=(0x%08x,0x%08x) "
                        "opcodes=(0x%08x,0x%08x)" % (e["name"], ce[0], ce[1], e["match"], e["mask"]))
                skipped["dup_core"] = skipped.get("dup_core", 0) + 1
                continue
            if key in by_enc:
                skipped["dup_enc"] = skipped.get("dup_enc", 0) + 1
                continue
            by_name[e["name"]] = e
            by_enc[key] = e["name"]
            kept += 1
        per_file[fname] = kept
        for k, v in sk.items():
            if v:
                skipped[k] = skipped.get(k, 0) + v

    ents = list(by_name.values())
    # 特化优先：固定位越多越靠前；同位数按名字排序，保证输出稳定。
    ents.sort(key=lambda e: (-bin(e["mask"]).count("1"), e["name"]))
    return ents, skipped, per_file, src_seen


def git_info(opcodes_dir):
    """返回 (commit, commit 日期)；非 git 仓库时给出占位符。"""
    try:
        out = subprocess.run(
            ["git", "-C", str(opcodes_dir), "log", "-1", "--format=%H%n%ci"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, check=True,
        ).stdout.strip().splitlines()
        return out[0], out[1]
    except (subprocess.CalledProcessError, FileNotFoundError, IndexError):
        return "unknown", "unknown"


def emit_go(ents, out_path, opcodes_dir, skipped=None):
    skipped = skipped or {}
    commit, date = git_info(opcodes_dir)
    n32 = sum(1 for e in ents if e["len"] == 4)
    n16 = len(ents) - n32
    ext_counts = {}
    for e in ents:
        ext_counts[e["ext"]] = ext_counts.get(e["ext"], 0) + 1
    ext_line = "、".join(f"{k}:{v}" for k, v in sorted(ext_counts.items()))
    files = " ".join(sorted({e["src"] for e in ents}))

    out = []
    out.append("// Code generated by models/iss/scripts/gen_decode.py; DO NOT EDIT.")
    out.append("//")
    out.append("// 功能：riscv-opcodes 生成的全量译码表（generatedEntries），由 TOOLS 轨维护；")
    out.append("// 与 tables_core.go 的手写 entries 在 init 阶段合并进 Entries。")
    out.append("//")
    out.append("// 源仓库：riscv-opcodes（外部参考语料，未随仓分发）")
    out.append(f"// 源 commit：{commit}（{date}）")
    out.append("// 复现：设置环境变量 RISCV_OPCODES（或用 --opcodes DIR）指向 riscv-opcodes 仓库")
    out.append(f"// 条目总数：{len(ents)}（32 位 {n32} / 16 位压缩 {n16}）")
    out.append(f"// 扩展分布：{ext_line}")
    out.append(f"// 与 tables_core.go 同名同编码而跳过：{skipped.get('dup_core', 0)} 条"
               f"（scan 线性扫描，不重复生成）")
    out.append(f"// 源扩展文件：{files}")
    out.append("//")
    out.append("// 生成规则：")
    out.append("//   - Match/Mask 直接换算自 riscv-opcodes 的固定位说明（MSB..LSB=VAL）。")
    out.append("//   - Entry.Name = 源文件里的规范名（小写，压缩为 c.xxx），即 cpu.Register 的键。")
    out.append("//   - 伪指令（$pseudo_op）、$import 别名不生成；RV64D/Q/H/S/Zc/加密扩展一律排除")
    out.append("//     （A-17：D 指令一律非法指令）。厂商扩展不在 riscv-opcodes，由 XT 轨手写。")
    out.append("//   - 带 rm 的浮点条目统一用 FmtR4（契约中唯一填充 Insn.Rm 的格式），")
    out.append("//     vsetvl 用 FmtV（需要 Rs2 承载 AVL），压缩条目用 FmtCustom（执行前已展开）。")
    out.append("//   - 排序：固定位数从多到少，其次按名字。scan 取首个匹配，故特化条目必须先命中。")
    out.append("//")
    out.append("// @spec-ref RISC-V Unprivileged ISA §2 编码约定；spec/design/iss_contract.md §2")
    out.append("// @agent-caution 该文件由脚本生成；手改会被覆盖。条目改名等于更换执行器注册键。")
    out.append("")
    out.append("package isa")
    out.append("")
    out.append("// generatedEntries 是 riscv-opcodes 生成的全量表（不含 tables_core.go 的手写条目）。")
    out.append("var generatedEntries = []*Entry{")
    for e in ents:
        out.append(
            "\t{Name: %s, Match: 0x%08x, Mask: 0x%08x, Fmt: %s, Ext: %s, Len: %d},"
            % (
                json.dumps(e["name"]),
                e["match"],
                e["mask"],
                FMT[e["fmt"]],
                json.dumps(e["ext"]),
                e["len"],
            )
        )
    out.append("}")
    out.append("")
    out.append("// init 把生成表并入 Entries；table.go 的 init 已先合入 coreEntries，故核心条目优先。")
    out.append("func init() { AddEntries(generatedEntries...) }")
    out.append("")
    return "\n".join(out)


# ── 对账 ──────────────────────────────────────────────────────────────────────
ROW_RE = re.compile(r"^\|\s*`([^`]+)`\s*\|\s*([^|]+?)\s*\|")
STATUS_READY = "READY"


def read_matrix_ready(matrix_path):
    """从指令矩阵抽取 READY 行，返回 (ready: dict[name]=ext, family_rows: list[str])。"""
    ready = {}
    families = []
    for line in matrix_path.read_text(encoding="utf-8").splitlines():
        if not line.startswith("|"):
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(cells) < 6 or cells[-1].strip("* ") != STATUS_READY:
            continue
        mnemonic = cells[0].strip("` ")
        ext = cells[1].strip("` ")
        if any(ch in mnemonic for ch in "/*…") or "/" in mnemonic:
            families.append(mnemonic)
            continue
        name = mnemonic.lower().replace(" ", "")
        # 手册笔误：表 3.2 写 MULHS，标准是 MULHSU（矩阵 §3.1 已说明）。
        if name == "mulhs":
            name = "mulhsu"
        ready[name] = ext
    return ready, families


def reconcile(ents, matrix_path, core_names=()):
    """矩阵 READY 集合 vs 实际可译码集合（生成表 + 手写表）逐项对账。"""
    ready, families = read_matrix_ready(matrix_path)
    gen = {e["name"]: e["ext"] for e in ents}
    core = set(core_names)
    missing = sorted(n for n in ready if n not in gen and n not in core)
    by_owner = {}
    for n in missing:
        by_owner.setdefault(ready[n], []).append(n)
    return {
        "ready_total": len(ready),
        "ready_family_rows": families,
        "covered_by_generated": sum(1 for n in ready if n in gen),
        "covered_by_core": sorted(n for n in ready if n in core),
        "missing_total": len(missing),
        "missing_by_ext": {k: sorted(v) for k, v in sorted(by_owner.items())},
        # 生成表比矩阵 READY 多出来的条目：矩阵只逐条列举了基础与厂商指令，
        # RVV/Zb*/Zfh/Zfa 等以「族」或整章声明，故这里数量很大，属预期。
        "generated_not_in_matrix": sorted(n for n in gen if n not in ready),
    }


def stats(ents, skipped, per_file, src_seen, opcodes_dir, matrix_path, core_names=()):
    by_ext = {}
    by_fmt = {}
    by_len = {}
    by_src = {}
    for e in ents:
        by_ext[e["ext"]] = by_ext.get(e["ext"], 0) + 1
        by_fmt[e["fmt"]] = by_fmt.get(e["fmt"], 0) + 1
        by_len[e["len"]] = by_len.get(e["len"], 0) + 1
        by_src[e["src"]] = by_src.get(e["src"], 0) + 1
    commit, date = git_info(opcodes_dir)
    rec = reconcile(ents, matrix_path, core_names) if matrix_path.is_file() else None
    return {
        "commit": commit,
        "commit_date": date,
        "opcodes_dir": str(opcodes_dir),
        "sources": src_seen,
        "per_file": per_file,
        "total": len(ents),
        "by_len": {str(k): v for k, v in sorted(by_len.items())},
        "by_ext": dict(sorted(by_ext.items())),
        "by_fmt": dict(sorted(by_fmt.items())),
        "by_src": dict(sorted(by_src.items())),
        "skipped": skipped,
        "reconcile": rec,
    }


def main(argv):
    ap = argparse.ArgumentParser(description="riscv-opcodes → models/iss/internal/isa/tables_gen.go")
    ap.add_argument("--opcodes", type=Path, default=DEFAULT_OPCODES,
                    help="riscv-opcodes 仓库路径（默认取环境变量 RISCV_OPCODES）")
    ap.add_argument("--out", type=Path, default=OUT_PATH, help="输出文件")
    ap.add_argument("--matrix", type=Path, default=MATRIX_PATH,
                    help="指令矩阵（用于 READY 对账）")
    ap.add_argument("--check", action="store_true", help="只校验输出是否最新，不写文件")
    ap.add_argument("--stats", action="store_true", help="打印统计/对账（JSON）")
    ap.add_argument("--no-gofmt", action="store_true", help="跳过 gofmt 规整")
    args = ap.parse_args(argv)

    opcodes_dir = args.opcodes.resolve()
    if not (opcodes_dir / "extensions").is_dir():
        print(
            f"error: {opcodes_dir} 不是 riscv-opcodes 仓库（缺 extensions/）。\n"
            "       请用 --opcodes DIR 指定，或设置环境变量 RISCV_OPCODES 指向该仓库；\n"
            "       riscv-opcodes 属外部参考语料，未随本仓分发。",
            file=sys.stderr,
        )
        return 2

    core = load_core_entries(CORE_TABLE, CORE_CONST)
    ents, skipped, per_file, src_seen = collect(opcodes_dir, CORE_TABLE)
    text = emit_go(ents, args.out, opcodes_dir, skipped)

    if args.check:
        old = args.out.read_text(encoding="utf-8") if args.out.is_file() else ""
        # gofmt 会影响行内对齐，校验时用规整后的内容比较。
        new = text if args.no_gofmt else gofmt_text(args.out, text)
        if old != new:
            print(f"check failed: {args.out} 不是最新生成结果", file=sys.stderr)
            return 1
        print(f"check ok: {args.out}（{len(ents)} 条）")
        return 0

    args.out.parent.mkdir(parents=True, exist_ok=True)
    final = text
    if not args.no_gofmt:
        final = gofmt_text(args.out, text)
    args.out.write_text(final, encoding="utf-8")
    print(f"wrote {args.out}（{len(ents)} 条）")

    if args.stats:
        print(json.dumps(stats(ents, skipped, per_file, src_seen, opcodes_dir, args.matrix,
                               sorted(core)),
                         ensure_ascii=False, indent=2))
    return 0


def gofmt_text(path, text):
    """用 gofmt 规整生成文本；无 gofmt 时原样返回（脚本仍可用）。"""
    try:
        res = subprocess.run(["gofmt", "-s"], input=text,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             universal_newlines=True)
    except FileNotFoundError:
        return text
    if res.returncode != 0:
        print(f"warning: gofmt 失败（{res.stderr.strip()}），保留未规整输出", file=sys.stderr)
        return text
    return res.stdout


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
