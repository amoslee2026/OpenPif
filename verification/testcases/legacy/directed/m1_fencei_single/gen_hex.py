#!/usr/bin/env python3
# =============================================================================
# gen_hex.py —— m1_fencei_single 的**免工具链** hex 生成器（也是本用例 hex 的真源）
#
# 为什么需要它：本机没有 RISC-V 工具链（`riscv64-unknown-elf-gcc` 不在 PATH / 也不在
#   任何 `RISCV_PREFIX` 下），而 `ooo_gate.sh` 只吃 `verification/testcases/directed/<case>/<case>.hex`。
#   本脚本用 60 行把 `m1_fencei_single.S` 里的**同一串指令**（一一对应，含标签与
#   `la`/`li` 的展开）编码成 32 位字，输出与其它用例一致的 `@<base>` + 每行一个字的
#   hex 格式。
#
# 口径纪律：
#   * 只用 `m1_fencei_single.S` 里出现的助记符（lui/addi/add/sd/auipc/jalr/jal/bne）；
#   * `la rd, label` = auipc + addi(pcrel lo12)，与 GNU as 的 `%pcrel_hi/lo` 同式；
#   * 每条指令 4 B（用例 `.option norvc`），PC 严格 4 对齐；
#   * 任何无法编码的助记符 ⇒ **报错退出**（绝不静默产出错 hex）。
#
# 用法: python3 gen_hex.py [--out m1_fencei_single.hex]
# =============================================================================
import argparse
import os
import re
import sys

BASE = 0x80000000

# --- 32 位编码器 -------------------------------------------------------------
R = 0x33
I = 0x13
I32 = 0x1B
S = 0x23
B = 0x63
U = 0x37
AUIPC = 0x17
J = 0x6F
JALR = 0x67
FENCE_I = 0x0000100F


def r_type(f7, rs2, rs1, f3, rd, op):
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def i_type(imm, rs1, f3, rd, op):
    assert -2048 <= imm <= 2047, imm
    return ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def s_type(imm, rs2, rs1, f3, op):
    assert -2048 <= imm <= 2047, imm
    imm &= 0xFFF
    return (((imm >> 5) & 0x7F) << 25) | (rs2 << 20) | (rs1 << 15) | \
           (f3 << 12) | ((imm & 0x1F) << 7) | op


def b_type(imm, rs2, rs1, f3):
    assert -4096 <= imm <= 4094 and (imm & 1) == 0, imm
    imm &= 0x1FFF
    return (((imm >> 12) & 1) << 31) | (((imm >> 5) & 0x3F) << 25) | \
           (rs2 << 20) | (rs1 << 15) | (f3 << 12) | \
           (((imm >> 1) & 0xF) << 8) | (((imm >> 11) & 1) << 7) | B


def j_type(imm, rd):
    assert -1048576 <= imm <= 1048574 and (imm & 1) == 0, imm
    imm &= 0x1FFFFF
    return (((imm >> 20) & 1) << 31) | (((imm >> 1) & 0x3FF) << 21) | \
           (((imm >> 11) & 1) << 20) | (((imm >> 12) & 0xFF) << 12) | \
           (rd << 7) | J


def u_type(imm20, rd, op=U):
    assert 0 <= imm20 <= 0xFFFFF, imm20
    return (imm20 << 12) | (rd << 7) | op


REGS = {'zero': 0, 'ra': 1, 'sp': 2, 'gp': 3, 'tp': 4, 't0': 5, 't1': 6,
        't2': 7, 's0': 8, 's1': 9, 'a0': 10, 'a1': 11, 'a2': 12, 'a3': 13,
        'a4': 14, 'a5': 15, 'a6': 16, 'a7': 17, 's2': 18, 's3': 19,
        's4': 20, 's5': 21, 's6': 22, 's7': 23, 's8': 24, 's9': 25,
        's10': 26, 's11': 27, 't3': 28, 't4': 29, 't5': 30, 't6': 31}


def reg(tok):
    tok = tok.strip().lstrip('%')
    if tok not in REGS:
        raise SystemExit('unknown register: %r' % tok)
    return REGS[tok]


def num(tok):
    tok = tok.strip()
    return int(tok, 0)


# --- 解析 .S（只认本用例用到的子集）-----------------------------------------
def parse(path):
    """返回 [(kind, ...)]：('insn', mnem, args, lineno) 或 ('label', name)。"""
    out = []
    for lineno, raw in enumerate(open(path, encoding='utf-8'), 1):
        line = re.sub(r'//.*|#.*', '', raw).strip()
        if not line or line.startswith('.'):
            continue
        if line.endswith(':'):
            out.append(('label', line[:-1]))
            continue
        m = re.match(r'([a-z_.0-9]+)\s*(.*)$', line)
        if not m:
            raise SystemExit('cannot parse line %d: %r' % (lineno, raw))
        mnem, rest = m.group(1), m.group(2).strip()
        args = [a.strip() for a in rest.split(',')] if rest else []
        out.append(('insn', mnem, args, lineno))
    return out


def nwords(mnem):
    """每个助记符占几个 32-bit 字（`la` 是 auipc+addi 两条）。"""
    return 2 if mnem == 'la' else 1


def build(items):
    """两遍：先定位标签（按每条 4 B 累计），再编码。

    `1b`/`1f` 是 RISC-V as 的**数字局部标签**（`1:` 可重复出现），故按出现位置
    列表存，再按引用方向取最近的一个。
    """
    label_at = {}
    pc = BASE
    for it in items:
        if it[0] == 'label':
            label_at.setdefault(it[1], []).append(pc)
        else:
            pc += 4 * nwords(it[1])

    def resolve(ref, here):
        base = ref[:-1] if (len(ref) > 1 and ref[-1] in 'bf' and ref[:-1].isdigit()) else None
        if base is not None:
            cands = label_at.get(base, [])
            if ref.endswith('b'):
                ok = [p for p in cands if p <= here]
                if not ok:
                    raise SystemExit('no backward label %r' % ref)
                return ok[-1]
            ok = [p for p in cands if p > here]
            if not ok:
                raise SystemExit('no forward label %r' % ref)
            return ok[0]
        if ref not in label_at:
            raise SystemExit('unknown label %r' % ref)
        return label_at[ref][-1]
    words = []
    pc = BASE
    for it in items:
        if it[0] == 'label':
            continue
        _, mnem, args, lineno = it
        try:
            if mnem == 'fence.i':
                words.append(FENCE_I)
            elif mnem == 'lui':
                # GNU as 口径：`lui rd, imm` 的 imm 就是 bit31:12 这 20 位原值
                # （即 rd = imm << 12），与 `%hi()` 不同名不同义。
                words.append(u_type(num(args[1]), reg(args[0])))
            elif mnem == 'auipc':
                words.append(u_type(num(args[1]), reg(args[0]), AUIPC))
            elif mnem == 'addi':
                words.append(i_type(num(args[2]), reg(args[1]), 0, reg(args[0]), I))
            elif mnem == 'add':
                words.append(r_type(0, reg(args[2]), reg(args[1]), 0, reg(args[0]), R))
            elif mnem == 'addiw':                      # OP-IMM-32：结果符号扩展到 64 bit
                words.append(i_type(num(args[2]), reg(args[1]), 0, reg(args[0]), I32))
            elif mnem == 'slli':                       # OP-IMM f3=001（funct7=0，shamt 6 bit）
                sh = num(args[2])
                assert 0 <= sh <= 63, sh
                words.append(i_type(sh, reg(args[1]), 1, reg(args[0]), I))
            elif mnem == 'sd':
                m = re.match(r'(-?(?:0x[0-9a-fA-F]+|\d+))\((.*)\)', args[1])
                words.append(s_type(num(m.group(1)), reg(args[0]), reg(m.group(2)), 3, S))
            elif mnem == 'jal':
                m = re.match(r'([A-Za-z_.0-9]+)([+-]\d+)?$', args[1])
                tgt = resolve(m.group(1), pc) + (int(m.group(2)) if m.group(2) else 0)
                words.append(j_type(tgt - pc, reg(args[0])))
            elif mnem == 'jr':                         # jr rs → jalr x0, 0(rs)
                words.append(i_type(0, reg(args[0]), 0, 0, JALR))
            elif mnem == 'jalr':
                m = re.match(r'(-?(?:0x[0-9a-fA-F]+|\d+))\((.*)\)', args[0])
                if m:
                    words.append(i_type(num(m.group(1)), reg(m.group(2)), 0, 0, JALR))
                else:
                    words.append(i_type(0, reg(args[0]), 0, 0, JALR))
            elif mnem == 'bne':
                m = re.match(r'([A-Za-z_.0-9]+)([+-]\d+)?$', args[2])
                tgt = resolve(m.group(1), pc) + (int(m.group(2)) if m.group(2) else 0)
                words.append(b_type(tgt - pc, reg(args[1]), reg(args[0]), 1))
            elif mnem == 'la':                          # auipc+addi（同一条 .S 里两条字）
                delta = resolve(args[1], pc) - pc
                hi = ((delta + 0x800) >> 12) & 0xFFFFF
                lo = delta - (hi << 12)
                words.append(u_type(hi, reg(args[0]), AUIPC))
                words.append(i_type(lo, reg(args[0]), 0, reg(args[0]), I))
            else:
                raise SystemExit('unsupported mnemonic %r at line %d' % (mnem, lineno))
        except Exception as exc:                      # noqa: BLE001
            raise SystemExit('line %d %r: %s' % (lineno, mnem, exc))
        pc += 4 * nwords(mnem)
    return words


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser()
    ap.add_argument('--out', default=os.path.join(here, 'm1_fencei_single.hex'))
    a = ap.parse_args()
    items = parse(os.path.join(here, 'm1_fencei_single.S'))
    words = build(items)
    with open(a.out, 'w', encoding='utf-8') as f:
        f.write('@%08x\n' % BASE)
        for w in words:
            f.write('%08x\n' % w)
    print('wrote %s (%d instructions, %d B)' % (a.out, len(words), 4 * len(words)))
    return 0


if __name__ == '__main__':
    sys.exit(main())
