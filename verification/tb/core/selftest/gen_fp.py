#!/usr/bin/env python3
# gen_fp.py — 生成 core 级 FP 定向自检 ELF（fld 常量 → fadd/fmul/FMA → fsd → ld → tohost）
#
# `--case` 选择定向用例（每个用例一个 ELF，全 PASS 才写 tohost=1）：
#   fp        原有 FADD/FMUL/FMA 六变体 + 单条 fld/多条 fsd（I-10 / I-10c）
#   cmp       FP→int 目的（I-10b）：feq.d/flt.d/fle.d/fclass.d/fmv.x.d → 整数寄存器
#   i2f       int→FP 源（I-10d）：fcvt.d.{w,wu,l,lu} 与 fmv.d.x 的整数源
#   dual-fld  同拍两条 fld 完成（I-10f）：独立地址的相邻 fld
#   rvc-fp    RVC 的 FP load/store（I-66）：c.fld/c.fsd 展开后必须打 FP 型
#   f0-dst    f0 是合法目的（I-67）：写 f0 后立刻读回；x0 零语义不变
#   flush     redirect 跨过在飞的 FDIV（I-68）：被释放的 fp preg 复用不得被迟到写回污染
#
# 覆盖 I-10 / I-10c 的端到端接线：
#   * `fp_req_t.src2`（fs2）与 `src3`（FMA 的 rs3）
#   * `neg_prod`/`neg_add` 四个 FMA opcode 变体（fmadd/fmsub/fnmsub/fnmadd）
#   * FP load（fld，走 fp PRF 的 fw1 写口）与 FP store（fsd，走 fp PRF 第 4 读口）
#   * `uop.is_fp`（I-10c）：LSU 按 decode 打标判 LOAD-FP/STORE-FP
#
# 程序（M 模式，裸机，无工具链）：
#   1) `auipc` 算出 scratch(0x8000_2000) 与 tohost(0x8000_1000) 地址——不能用 `lui`
#      （会把 bit31 符号扩展成 0xFFFF_FFFF_8000_xxxx，AXI 越界）；
#   2) 整数 store 把 1.5 的位型写进 scratch，**一次** fld 进 f1；
#   3) 全部操作数由 f1 派生：f2 = f1+f1 = 3.0，f3 = f2+f2 = 6.0；
#   4) 每个结果 fsd 到 scratch、ld 回整数寄存器与期望位型比较（不等 → fail）；
#   5) 每次比较后 `xor t4,t1,t1; add t4,t0,t4` 刷新下一次的基址：该链依赖本拍的
#      load 结果，保证相邻两条 FP store 不会同拍发射（core_top 的 fp_st 单口契约）。
#
#   期望（a=1.5, b=3.0, c=6.0）：
#     fadd  a+c = 7.5     fmul a*b = 4.5
#     fmadd a*b+c = 10.5  fmsub a*b-c = -1.5
#     fnmsub -a*b+c = 1.5 fnmadd -a*b-c = -10.5
#
# 为什么 fp 用例只做一次 fld：该用例只验证 FMA/加法类数据通路；FP-load 完成口
# 的同拍双条场景由 `--case dual-fld` 单独覆盖（I-10f）。
#
# 用法:
#   python3 verification/tb/core/selftest/gen_fp.py --out /tmp/fp.elf [--case fp|cmp|i2f|dual-fld|rvc-fp|f0-dst|flush] [--listing]
import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_selftest as gs  # noqa: E402（复用同一套指令编码与 ELF64 写出）

BASE = gs.BASE
TOHOST = gs.TOHOST

X0 = 0
T0, T1, T2, T3, T4 = 5, 6, 7, 28, 29
T5, T6 = 30, 31
A0, A1 = 10, 11

OP_LOAD_FP = 0x07
OP_STORE_FP = 0x27
OP_OP_FP = 0x53
OP_STORE = 0x23
OP_LOAD = 0x03
OP_OP = 0x33

F1, F2, F3, F4, F5, F6, F7, F8, F9 = 1, 2, 3, 4, 5, 6, 7, 8, 9

D_15 = 0x3FF8000000000000    # 1.5   （唯一的 fld 常量）
D_45 = 0x4012000000000000    # 4.5
D_75 = 0x401E000000000000    # 7.5
D_105 = 0x4025000000000000   # 10.5
D_M15 = 0xBFF8000000000000   # -1.5
D_M105 = 0xC025000000000000  # -10.5
D_6 = 0x4018000000000000     # 6.0
D_3 = 0x4008000000000000     # 3.0
D_M1 = 0xBFF0000000000000    # -1.0
D_1 = 0x3FF0000000000000     # 1.0
D_2 = 0x4000000000000000     # 2.0

# RVC 的 FP load/store 只能编码 f8..f15 / x8..x15 与 0..248 的 8 B 对齐偏移。
C_F8, C_F9, C_F10, C_F11 = 8, 9, 10, 11
C_X8 = 8
C_NOP = 0x0001               # c.nop


def _rvc_pair(h0, h1=C_NOP):
    """两条 16 bit 指令打包成一个 32 bit 取指字（低半字在前）。

    指令流里**混排** 16/32 bit 会让 `_assemble` 的「4 B/项」地址口径失效，
    所以 RVC 指令一律成对出现：32 bit 字仍占 4 B，PC 记账与分支偏移不变。
    """
    return (h0 & 0xFFFF) | ((h1 & 0xFFFF) << 16)


def c_fld(fd, rs1, imm):
    """C.FLD fd, imm(rs1)（q=00/funct3=001；fd/rs1 ∈ f8..f15 / x8..x15）。"""
    assert 8 <= fd <= 15 and 8 <= rs1 <= 15 and 0 <= imm < 256 and imm % 8 == 0
    return (0b001 << 13) | (((imm >> 3) & 0x7) << 10) | ((rs1 - 8) << 7) | \
           (((imm >> 6) & 0x3) << 5) | ((fd - 8) << 2) | 0b00


def c_fsd(fs2, rs1, imm):
    """C.FSD fs2, imm(rs1)（q=00/funct3=101）。"""
    assert 8 <= fs2 <= 15 and 8 <= rs1 <= 15 and 0 <= imm < 256 and imm % 8 == 0
    return (0b101 << 13) | (((imm >> 3) & 0x7) << 10) | ((rs1 - 8) << 7) | \
           (((imm >> 6) & 0x3) << 5) | ((fs2 - 8) << 2) | 0b00


def li64(rd, val):
    """把常量 `val`（低 32 位为 0）装入 rd：lui + slli 32。

    LUI 只改高 20 位（低 12 位清零）并把结果符号扩展到 64 位；`slli 32`
    后低 32 位为 0、高 32 位正是 val 的高半字，对任意 hi32 都成立。
    """
    assert (val & 0xFFFF_FFFF) == 0, "li64 只支持低 32 位为 0 的常量"
    hi20 = ((val >> 32) >> 12) & 0xFFFFF
    return [gs.u_type(0x37, rd, hi20),                # lui   rd, hi20（高半字）
            gs.i_type(0x13, rd, 0b001, rd, 32)]       # slli  rd, rd, 32 → 常量


def enc_fma(opc, rs3, rs2, rs1, rd, fmt=0b01, rm=0b111):
    return (rs3 << 27) | (fmt << 25) | (rs2 << 20) | (rs1 << 15) | (rm << 12) | \
           (rd << 7) | opc


def fld(fd, rs1, imm):
    return gs.i_type(OP_LOAD_FP, fd, 0b011, rs1, imm)


def fsd(rs2, rs1, imm):
    return gs.s_type(OP_STORE_FP, 0b011, rs1, rs2, imm)


def fop(f7, fd, rs1, rs2):
    # f7 = {funct5[4:0], fmt[1:0]}：fadd.d=0x01、fsub.d=0x05、fmul.d=0x09、fdiv.d=0x0D
    return gs.r_type(OP_OP_FP, fd, 0b111, rs1, rs2, f7)


def _assemble(p):
    """把 [desc, word|('branch',rs1,rs2,label)|('beq',rs1,rs2,label)|('jal',label)|label]
    解析成 (words, listing)；分支目标用两遍解析（地址 = BASE + 4 × 指令下标）。

    标签项是 ["<label:name>", name]（第二列是 str），不占地址。
    """
    # ---- 解析标签：地址 = BASE + 4 × 指令下标（label 不占地址）------------
    addr = {}
    idx = 0
    for e in p:
        if isinstance(e[1], str):
            addr[e[1]] = BASE + 4 * idx
        else:
            idx += 1
    words, listing = [], []
    for e in p:
        if isinstance(e[1], str):
            listing.append((None, "  %s:" % e[1]))
            continue
        txt, w = e
        if isinstance(w, tuple) and w[0] == "branch":
            _, rs1, rs2, label = w
            w = gs.b_type(0x63, 0b001, rs1, rs2, addr[label] - (BASE + 4 * len(words)))
        elif isinstance(w, tuple) and w[0] == "beq":
            _, rs1, rs2, label = w
            w = gs.b_type(0x63, 0b000, rs1, rs2, addr[label] - (BASE + 4 * len(words)))
        elif isinstance(w, tuple) and w[0] == "jal":
            w = gs.j_type(0x6F, X0, addr[w[1]] - (BASE + 4 * len(words)))
        words.append(w)
        listing.append((w, txt))
    return words, listing


def _emit_prologue(p):
    """scratch = 0x8000_2000（t0）、tohost = 0x8000_1000（t3）。"""
    p.append(["  auipc t0, 2            # scratch = 0x8000_2000", gs.u_type(0x17, T0, 2)])
    p.append(["  auipc t3, 1            # 0x8000_1004", gs.u_type(0x17, T3, 1)])
    p.append(["  addi  t3, t3, -4       # tohost = 0x8000_1000",
              gs.i_type(0x13, T3, 0b000, T3, -4)])


def _emit_epilogue(p):
    """fail → tohost = 3，pass → tohost = 1，两者都自旋。"""
    p.append(["  jal   x0, pass", ("jal", "pass")])
    p.append(["<label:fail>", "fail"])
    p.append(["  addi  a0, x0, 3         # fail: tohost = 3",
              gs.i_type(0x13, A0, 0b000, X0, 3)])
    p.append(["  sd    a0, 0(t3)", gs.s_type(OP_STORE, 0b011, T3, A0, 0)])
    p.append(["  jal   x0, 0             # 自旋", gs.j_type(0x6F, X0, 0)])
    p.append(["<label:pass>", "pass"])
    p.append(["  addi  a1, x0, 1         # pass: tohost = 1",
              gs.i_type(0x13, A1, 0b000, X0, 1)])
    p.append(["  sd    a1, 0(t3)", gs.s_type(OP_STORE, 0b011, T3, A1, 0)])
    p.append(["  jal   x0, 0             # 自旋", gs.j_type(0x6F, X0, 0)])


def _sx12(v):
    """12 位无符号位型 → i_type 需要的有符号立即数。"""
    v &= 0xFFF
    return v - 0x1000 if v >= 0x800 else v


def _u32(rd, v):
    """rd = zext32(v)（v 按 32 位位型解释）；lui+addi 只负责低 32 位，slli/srli 清高半字。

    lui 的立即数是「v 的 bits[31:12] **加进位**」：低 12 位 bit11=1 时 addi 的
    12 位有符号立即数会借位，必须把 hi20 加 1 才能得到同一 32 位位型。
    """
    lo12 = v & 0xFFF
    hi20 = ((v >> 12) & 0xFFFFF) + (1 if lo12 >= 0x800 else 0)
    return [gs.u_type(0x37, rd, hi20 & 0xFFFFF),
            gs.i_type(0x13, rd, 0b000, rd, _sx12(lo12)),
            gs.i_type(0x13, rd, 0b001, rd, 32),      # slli rd, rd, 32
            gs.i_type(0x13, rd, 0b101, rd, 32)]      # srli rd, rd, 32 → zext32


def li_any(rd, val, tmp=A0):
    """任意 64 位常量装入 rd（低半字借 tmp，tmp 不得与 rd 相同）。"""
    val &= (1 << 64) - 1
    lo = val & 0xFFFF_FFFF
    hi = (val >> 32) & 0xFFFF_FFFF
    if hi == 0:
        return _u32(rd, lo)
    seq = _u32(rd, hi) + [gs.i_type(0x13, rd, 0b001, rd, 32)]   # slli rd, rd, 32
    seq += _u32(tmp, lo)
    seq += [gs.r_type(OP_OP, rd, 0b000, rd, tmp, 0x00)]         # add rd, rd, tmp
    return seq


def build_fp():
    """I-10/I-10c 主体用例：FADD/FMUL/FMA 六变体 + 一条 fld + 多条 fsd。"""
    p = []

    def emit(desc, word_or_tuple):
        p.append([desc, word_or_tuple])

    def lbl(name):
        p.append(["<label:%s>" % name, name])

    def branch(rs1, rs2, label, desc):
        p.append([desc, ("branch", rs1, rs2, label)])

    def jump(label, desc):
        p.append([desc, ("jal", label)])

    emit("  auipc t0, 2            # scratch = 0x8000_2000", gs.u_type(0x17, T0, 2))
    emit("  auipc t3, 1            # 0x8000_1004", gs.u_type(0x17, T3, 1))
    emit("  addi  t3, t3, -4       # tohost = 0x8000_1000", gs.i_type(0x13, T3, 0b000, T3, -4))

    for w in li64(T1, D_15):
        emit("  li64  t1, 1.5", w)
    emit("  sd    t1, 0(t0)        # 常量 1.5 的位型", gs.s_type(OP_STORE, 0b011, T0, T1, 0))
    emit("  fld   f1, 0(t0)        # a = 1.5（FP load → fw1）", fld(F1, T0, 0))
    emit("  fadd.d f2, f1, f1      # b = 3.0（src2）", fop(0x01, F2, F1, F1))
    emit("  fadd.d f3, f2, f2      # c = 6.0（src2）", fop(0x01, F3, F2, F2))

    # 基址寄存器名：第一条 store 用 t0，之后固定用 t4（每次由 load 结果刷新）
    base_name = ["t0"]

    def check(fd, off, exp, txt):
        bn = base_name[0]
        b = T0 if bn == "t0" else T4
        emit("  fsd   f%0d, %d(%s)" % (fd, off, bn), fsd(fd, b, off))
        emit("  ld    t1, %d(%s)   # 读回（store→load 转发）" % (off, bn),
             gs.i_type(OP_LOAD, T1, 0b011, b, off))
        for w in li64(T2, exp):
            emit("  li64  t2, %s" % txt, w)
        branch(T1, T2, "fail", "  bne   t1, t2, fail    # %s" % txt)
        # 下一次的基址依赖本次 load 的结果 ⇒ 相邻两条 FP store 不可能同拍发射
        emit("  xor   t4, t1, t1      # t4 = 0（依赖 load）",
             gs.r_type(OP_OP, T4, 0b100, T1, T1, 0x00))
        emit("  add   t4, t0, t4      # t4 = scratch（下一次的基址）",
             gs.r_type(OP_OP, T4, 0b000, T0, T4, 0x00))
        base_name[0] = "t4"

    emit("  fadd.d f8, f1, f3      # 7.5", fop(0x01, F8, F1, F3))
    check(F8, 24, D_75, "7.5")
    emit("  fmul.d f9, f1, f2      # 4.5", fop(0x09, F9, F1, F2))
    check(F9, 32, D_45, "4.5")
    emit("  fmadd.d  f4, f1, f2, f3   # 10.5", enc_fma(0x43, F3, F2, F1, F4))
    check(F4, 40, D_105, "10.5")
    emit("  fmsub.d  f5, f1, f2, f3   # -1.5", enc_fma(0x47, F3, F2, F1, F5))
    check(F5, 48, D_M15, "-1.5")
    emit("  fnmsub.d f6, f1, f2, f3   # 1.5", enc_fma(0x4B, F3, F2, F1, F6))
    check(F6, 56, D_15, "1.5")
    emit("  fnmadd.d f7, f1, f2, f3   # -10.5", enc_fma(0x4F, F3, F2, F1, F7))
    check(F7, 64, D_M105, "-10.5")

    jump("pass", "  jal   x0, pass")

    lbl("fail")
    emit("  addi  a0, x0, 3         # fail: tohost = 3", gs.i_type(0x13, A0, 0b000, X0, 3))
    emit("  sd    a0, 0(t3)", gs.s_type(OP_STORE, 0b011, T3, A0, 0))
    emit("  jal   x0, 0             # 自旋", gs.j_type(0x6F, X0, 0))

    lbl("pass")
    emit("  addi  a1, x0, 1         # pass: tohost = 1", gs.i_type(0x13, A1, 0b000, X0, 1))
    emit("  sd    a1, 0(t3)", gs.s_type(OP_STORE, 0b011, T3, A1, 0))
    emit("  jal   x0, 0             # 自旋", gs.j_type(0x6F, X0, 0))

    return _assemble(p)


# =========================================================================
# I-10b：FP 源 / 整数目的（feq/flt/fle、fclass、fmv.x、fcvt.f2i）
# =========================================================================
def build_cmp():
    """a=1.5(f1)、b=3.0(f2) 由 1.5 位型 + fadd 派生；比较/分类/搬移/转换结果与期望整数比较。

    期望：feq.d(a,b)=0、flt.d(a,b)=1、fle.d(b,a)=0、
          fclass.d(a)=0x004（正规格化数 = bit2）、fmv.x.d(a)=1.5 位型、
          fcvt.w.d(a)=2、fcvt.l.d(a)=2（frm 恒 0 = RNE）。
    """
    p = []
    _emit_prologue(p)
    for w in li64(T1, D_15):
        p.append(["  li64  t1, 1.5", w])
    p.append(["  sd    t1, 0(t0)", gs.s_type(OP_STORE, 0b011, T0, T1, 0)])
    p.append(["  fld   f1, 0(t0)        # a = 1.5", fld(F1, T0, 0)])
    p.append(["  fadd.d f2, f1, f1      # b = 3.0", fop(0x01, F2, F1, F1)])

    def check_int(desc, word, exp, txt):
        """word 的结果必须等于 exp（int 比较，不经过内存）。"""
        p.append([desc, word])
        for w in li_any(T2, exp):
            p.append(["  li    t2, %s" % txt, w])
        p.append(["  bne   t1, t2, fail", ("branch", T1, T2, "fail")])

    check_int("  feq.d t1, f1, f2       # 1.5 == 3.0 ? 0",
              gs.r_type(OP_OP_FP, T1, 0b010, F1, F2, 0x51), 0, "0")
    check_int("  flt.d t1, f1, f2       # 1.5 < 3.0 ? 1",
              gs.r_type(OP_OP_FP, T1, 0b001, F1, F2, 0x51), 1, "1")
    check_int("  fle.d t1, f2, f1       # 3.0 <= 1.5 ? 0",
              gs.r_type(OP_OP_FP, T1, 0b000, F2, F1, 0x51), 0, "0")
    check_int("  fclass.d t1, f1        # 正规格化 = bit6 = 0x40",
              gs.r_type(OP_OP_FP, T1, 0b001, F1, X0, 0x71), 0x40, "0x40")
    check_int("  fmv.x.d t1, f1         # 位型 1.5",
              gs.r_type(OP_OP_FP, T1, 0b000, F1, X0, 0x71), D_15, "1.5 bits")
    check_int("  fcvt.w.d t1, f1        # 1.5 → 2（RNE）",
              gs.r_type(OP_OP_FP, T1, 0b111, F1, X0, 0x61), 2, "2")
    check_int("  fcvt.l.d t1, f1        # 1.5 → 2（RNE, rs2=2 表示 L）",
              gs.r_type(OP_OP_FP, T1, 0b111, F1, 2, 0x61), 2, "2l")

    _emit_epilogue(p)
    return _assemble(p)


# =========================================================================
# I-10d：整数源 → FP 目的（fcvt.*.{w,wu,l,lu}、fmv.*.x）
# =========================================================================
def build_i2f():
    """整数源必须经 P5 的整数读口读入；每个结果 fsd → ld 比位型。"""
    p = []
    _emit_prologue(p)
    # 基址依赖链：与 build_fp 相同，保证相邻 FP store 不同拍发射（fp_st 单口契约）
    base = {"reg": T0}

    def store_check(fd, off, exp, txt):
        b = base["reg"]
        p.append(["  fsd   f%0d, %d(%s)" % (fd, off, "t0" if b == T0 else "t4"),
                  fsd(fd, b, off)])
        p.append(["  ld    t1, %d(%s)" % (off, "t0" if b == T0 else "t4"),
                  gs.i_type(OP_LOAD, T1, 0b011, b, off)])
        for w in li_any(T2, exp):
            p.append(["  li    t2, %s" % txt, w])
        p.append(["  bne   t1, t2, fail", ("branch", T1, T2, "fail")])
        p.append(["  xor   t4, t1, t1", gs.r_type(OP_OP, T4, 0b100, T1, T1, 0x00)])
        p.append(["  add   t4, t0, t4", gs.r_type(OP_OP, T4, 0b000, T0, T4, 0x00)])
        base["reg"] = T4

    # fcvt.d.w  src = -1（有符号 32 → -1.0）
    p.append(["  addi  t1, x0, -1", gs.i_type(0x13, T1, 0b000, X0, -1)])
    p.append(["  fcvt.d.w f3, t1", gs.r_type(OP_OP_FP, F3, 0b111, T1, 0, 0x69)])
    store_check(F3, 24, D_M1, "-1.0")
    # fcvt.d.wu src = -1（无符号 32 → 4294967295.0 = 0x41EFFFFFFFE00000）
    p.append(["  addi  t1, x0, -1        # store_check 用过 t1，重装源",
              gs.i_type(0x13, T1, 0b000, X0, -1)])
    p.append(["  fcvt.d.wu f4, t1", gs.r_type(OP_OP_FP, F4, 0b111, T1, 1, 0x69)])
    store_check(F4, 32, 0x41EFFFFFFFE00000, "2^32-1")
    # fcvt.d.l  src = -1 → -1.0
    p.append(["  addi  t1, x0, -1        # store_check 用过 t1，重装源",
              gs.i_type(0x13, T1, 0b000, X0, -1)])
    p.append(["  fcvt.d.l f5, t1", gs.r_type(OP_OP_FP, F5, 0b111, T1, 2, 0x69)])
    store_check(F5, 40, D_M1, "-1.0 (L)")
    # fcvt.d.lu src = -1 = 2^64-1 → 0x43F0000000000000（1.8446744073709552e19）
    p.append(["  addi  t1, x0, -1        # store_check 用过 t1，重装源",
              gs.i_type(0x13, T1, 0b000, X0, -1)])
    p.append(["  fcvt.d.lu f6, t1", gs.r_type(OP_OP_FP, F6, 0b111, T1, 3, 0x69)])
    store_check(F6, 48, 0x43F0000000000000, "2^64-1")
    # fmv.d.x：整数位型原样搬进 fp
    for w in li64(T1, D_15):
        p.append(["  li64  t1, 1.5", w])
    p.append(["  fmv.d.x f7, t1", gs.r_type(OP_OP_FP, F7, 0b000, T1, 0, 0x79)])
    store_check(F7, 56, D_15, "1.5 bits")

    _emit_epilogue(p)
    return _assemble(p)


# =========================================================================
# I-10f：同拍两条 fld 完成（独立地址，必然同拍发射）
# =========================================================================
def build_dual_fld():
    """两条**独立**的 fld（不同地址、同拍就绪）→ 同拍发射 ⇒ 同拍完成。

    「同拍」的前提是两条 fld 都不能 replay：FP load 不做 store→load 转发
    （`ld_no_fwd_i`），若 E1 时还有更老的未 ack store 覆盖同一地址，它会进 LQ
    并在 `rpl_go`（只有 lane0）上排队 ⇒ 必然错拍完成。故这里用一条 64 拍的
    依赖链把两条 fld 的**基址寄存器**拖后，等 store 已经 wb_ack 之后再同拍发射。

    修复前：core_top 的 FP-load 完成口只取一条 lane，另一条的完成项被静默丢弃
    ⇒ 该 ROB 项永不完成 ⇒ 核在 `fadd.d f3, f1, f2` 处停死（DEADLOCK）。
    修复后：完成项经 FP-load 完成 FIFO（I-10f）逐条交付，两条都写 FP PRF。
    """
    p = []
    _emit_prologue(p)
    # scratch[0] = 1.5、scratch[8] = 4.5
    for w in li64(T1, D_15):
        p.append(["  li64  t1, 1.5", w])
    p.append(["  sd    t1, 0(t0)", gs.s_type(OP_STORE, 0b011, T0, T1, 0)])
    for w in li64(T1, D_45):
        p.append(["  li64  t1, 4.5", w])
    p.append(["  sd    t1, 8(t0)", gs.s_type(OP_STORE, 0b011, T0, T1, 8)])

    # 基址延迟链：t5 串行 64 个 addi（每拍 1 条 ⇒ 至少 64 拍），t6 = t0 + t5 之后
    # 两条 fld 才同时就绪（此时两个 store 早已 wb_ack，不会进 LQ replay）。
    p.append(["  addi  t5, x0, 0", gs.i_type(0x13, T5, 0b000, X0, 0)])
    for i in range(64):
        p.append(["  addi  t5, t5, 0        # 基址延迟链 %0d" % i,
                  gs.i_type(0x13, T5, 0b000, T5, 0)])
    p.append(["  add   t6, t0, t5", gs.r_type(OP_OP, T6, 0b000, T0, T5, 0x00)])

    # 双 fld：同拍就绪、地址不同、结果互不依赖 ⇒ 同拍发两条 MEM lane
    p.append(["  fld   f1, 0(t6)", fld(F1, T6, 0)])
    p.append(["  fld   f2, 8(t6)", fld(F2, T6, 8)])
    p.append(["  fadd.d f3, f1, f2      # 1.5 + 4.5 = 6.0",
              fop(0x01, F3, F1, F2)])
    # 第二组：同址两条 fld（不同目的寄存器），覆盖同拍完成 + 同 preg 源
    p.append(["  fld   f4, 0(t6)", fld(F4, T6, 0)])
    p.append(["  fld   f5, 8(t6)", fld(F5, T6, 8)])
    p.append(["  fsub.d f6, f5, f4      # 4.5 - 1.5 = 3.0",
              fop(0x05, F6, F5, F4)])

    # 结果校验：fsd + ld 位型比较（基址依赖链避免相邻 FP store 同拍发射）
    base = {"reg": T0}

    def store_check(fd, off, exp, txt):
        b = base["reg"]
        bn = "t0" if b == T0 else "t4"
        p.append(["  fsd   f%0d, %d(%s)" % (fd, off, bn), fsd(fd, b, off)])
        p.append(["  ld    t1, %d(%s)" % (off, bn), gs.i_type(OP_LOAD, T1, 0b011, b, off)])
        for w in li_any(T2, exp):
            p.append(["  li    t2, %s" % txt, w])
        p.append(["  bne   t1, t2, fail", ("branch", T1, T2, "fail")])
        p.append(["  xor   t4, t1, t1", gs.r_type(OP_OP, T4, 0b100, T1, T1, 0x00)])
        p.append(["  add   t4, t0, t4", gs.r_type(OP_OP, T4, 0b000, T0, T4, 0x00)])
        base["reg"] = T4

    store_check(F3, 64, D_6, "6.0")
    store_check(F6, 72, D_3, "3.0")

    _emit_epilogue(p)
    return _assemble(p)


# =========================================================================
# I-66：RVC 的 FP load/store（c.fld/c.fsd）必须按展开后的 opcode 打 FP 型
# =========================================================================
def build_rvc_fp():
    """c.fld/c.fsd：`is_fp` 必须取自**展开后**的 32 bit opcode（07/27）。

    `uop.inst` 保留 16 bit 原文，按 `inst[6:0]` 判型会把 c.fld 当整数 load
    （写 int PRF）、把 c.fsd 当整数 store（从 int PRF 取数据）。修复前：
      * c.fld f8 的值进 int PRF ⇒ 紧接着的 `fadd.d f9, f8, f8` 读不到（0），
      * c.fsd f9 的数据取 int PRF ⇒ 回读的位型对不上。
    修复后两条路径都走 fp 域，回读位型精确相等。
    """
    p = []
    _emit_prologue(p)
    for w in li64(T1, D_15):
        p.append(["  li64  t1, 1.5", w])
    p.append(["  sd    t1, 0(t0)", gs.s_type(OP_STORE, 0b011, T0, T1, 0)])
    p.append(["  addi  x8, t0, 0          # C.FLD/C.FSD 的基址（x8..x15）",
              gs.i_type(0x13, C_X8, 0b000, T0, 0)])

    # 1) c.fld f8, 0(x8) —— 走 fp PRF 写口；紧跟一条 FP 消费者
    p.append(["  [c.fld f8, 0(x8)][c.nop]", _rvc_pair(c_fld(C_F8, C_X8, 0))])
    p.append(["  fadd.d f9, f8, f8        # 1.5+1.5 = 3.0（f8 必须是 fp 值）",
              fop(0x01, C_F9, C_F8, C_F8)])
    # 2) c.fsd f9, 8(x8) —— fs2 必须从 fp PRF 读
    p.append(["  [c.fsd f9, 8(x8)][c.nop]", _rvc_pair(c_fsd(C_F9, C_X8, 8))])
    p.append(["  ld    t1, 8(t0)", gs.i_type(OP_LOAD, T1, 0b011, T0, 8)])
    for w in li_any(T2, D_3):
        p.append(["  li    t2, 3.0", w])
    p.append(["  bne   t1, t2, fail       # c.fsd 存的是 3.0 ?",
              ("branch", T1, T2, "fail")])
    # 3) 再 c.fld 回读刚由 c.fsd 写下的值 → FP 消费者 → 回读校验
    p.append(["  [c.fld f10, 8(x8)][c.nop]", _rvc_pair(c_fld(C_F10, C_X8, 8))])
    p.append(["  fadd.d f11, f10, f10      # 3.0+3.0 = 6.0",
              fop(0x01, C_F11, C_F10, C_F10)])
    p.append(["  fsd   f11, 16(t0)", fsd(C_F11, T0, 16)])
    p.append(["  ld    t1, 16(t0)", gs.i_type(OP_LOAD, T1, 0b011, T0, 16)])
    for w in li_any(T2, D_6):
        p.append(["  li    t2, 6.0", w])
    p.append(["  bne   t1, t2, fail       # c.fld 回读 3.0 → 6.0 ?",
              ("branch", T1, T2, "fail")])

    _emit_epilogue(p)
    return _assemble(p)


# =========================================================================
# I-67：f0 是合法目的（FP 没有零寄存器）；x0 的零语义必须保持
# =========================================================================
def build_f0_dst():
    """向 f0 写值后**立刻**读回：目的域必须真分配 preg 并置忙。

    修复前 `has_dst(arch!=0)` 把 f0 当"无目的"：不分配 preg、不置记分板忙位，
    数据仍落在 f0 的初值映射 preg0 上，但消费者（fmv.x.d / fadd）看到 preg0
    "就绪"照常发射 ⇒ 读到写回前的旧值（0）而非 1.5。
    修复后 f0 与其它 fd 一样分配、置忙、写回，两条读回都精确匹配；
    同时后半段验证 `addi x0, x0, 7` 之后 x0 仍读作 0（整数零寄存器语义未变）。
    """
    p = []
    _emit_prologue(p)
    for w in li64(T1, D_15):
        p.append(["  li64  t1, 1.5", w])
    p.append(["  sd    t1, 0(t0)", gs.s_type(OP_STORE, 0b011, T0, T1, 0)])
    p.append(["  fld   f1, 0(t0)", fld(F1, T0, 0)])
    p.append(["  fadd.d f2, f1, f1      # 3.0", fop(0x01, F2, F1, F1)])

    # 1) fmv.d.x f0 之后立刻 fmv.x.d 读回（RAW 必须被记分板拦住）
    p.append(["  fmv.d.x f0, t1", gs.r_type(OP_OP_FP, 0, 0b000, T1, 0, 0x79)])
    p.append(["  fmv.x.d t2, f0", gs.r_type(OP_OP_FP, T2, 0b000, 0, 0, 0x71)])
    p.append(["  bne   t2, t1, fail       # f0 写后立刻读 = 1.5 ?",
              ("branch", T2, T1, "fail")])

    # 2) f0 作为算术目的，再立刻读回
    p.append(["  fadd.d f0, f1, f2      # 1.5+3.0 = 4.5", fop(0x01, 0, F1, F2)])
    p.append(["  fmv.x.d t2, f0", gs.r_type(OP_OP_FP, T2, 0b000, 0, 0, 0x71)])
    for w in li_any(T4, D_45):
        p.append(["  li    t4, 4.5", w])
    p.append(["  bne   t2, t4, fail       # f0 算术写后立刻读 = 4.5 ?",
              ("branch", T2, T4, "fail")])

    # 3) x0 仍是零寄存器（f0 规则不得泄漏到整数域）
    p.append(["  addi  x0, x0, 7          # 写 x0：必须被丢弃",
              gs.i_type(0x13, X0, 0b000, X0, 7)])
    p.append(["  addi  t5, x0, 0", gs.i_type(0x13, T5, 0b000, X0, 0)])
    for w in li_any(T4, 0):
        p.append(["  li    t4, 0", w])
    p.append(["  bne   t5, t4, fail       # x0 仍为 0 ?", ("branch", T5, T4, "fail")])

    _emit_epilogue(p)
    return _assemble(p)


# =========================================================================
# I-68：redirect 跨过在飞的 FDIV，被释放的 fp preg 立刻被复用
# =========================================================================
def build_flush():
    """冷分支（首次执行 ⇒ uBTB 无项 ⇒ 预测不跳）+ 始终 taken ⇒ 必定 mispredict。

    落空路径上的 `fdiv.d f7` 是 19 拍的 FDSU 操作：它已被改名/发射（在飞），
    redirect 之后不会被重取。它的 fp preg 在 checkpoint 恢复时被释放，目标路径
    第一条 FP 写（`fadd.d f7`）立刻复用它。
      修复前：FDIV 的写回在 ~19 拍后无条件落到同一个 preg 上（1.0 覆盖 2.0），
              延迟链之后读 f7 看到 1.0 ⇒ 失败。
      修复后：fpu_top 按 flush_tag 取消比 flush 点年轻的在飞项，写回不出现；
              同时目标路径上新发射的 FP 操作（tag 更年轻，但**晚于** flush 拍）
              必须照常写回 ⇒ 第二个校验（f9 = 1.0+2.0 = 3.0）兜住"过度取消"。
    """
    p = []
    _emit_prologue(p)
    # 操作数必须在分支/除法发射前**早已就绪**：若 FDIV 的操作数依赖刚发射的
    # FP 结果，它会等到 redirect 之后才被放行（IQ 已冲刷）⇒ 根本不在飞，
    # 本用例就白测了（实测 pre-fix 会误判 PASS）。
    for w in li64(T1, D_1):
        p.append(["  li64  t1, 1.0", w])
    p.append(["  fmv.d.x f1, t1", gs.r_type(OP_OP_FP, F1, 0b000, T1, 0, 0x79)])
    for w in li64(T2, D_15):
        p.append(["  li64  t2, 1.5        # 填充：保证 f1 在分支/除法发射前就绪", w])

    # 冷分支：预测不跳、实际 taken ⇒ E1 mispredict。分支的操作数挂一条 6 拍整数
    # 依赖链：让分支比落空路径上的 FDIV 晚 6~7 拍解析，FDIV 才有机会真的进入
    # FDSU（实测分支立即解析时 IQ 还没把 FDIV 发出去就被 flush 掉了）。
    # 链寄存器必须用 t5：T3(t3) 是 prologue 的 tohost 指针，写它会静默改掉收尾 store。
    p.append(["  addi  t5, x0, 0", gs.i_type(0x13, T5, 0b000, X0, 0)])
    for i in range(6):
        p.append(["  addi  t5, t5, 0         # 分支解析延迟链 %0d" % i,
                  gs.i_type(0x13, T5, 0b000, T5, 0)])
    p.append(["  beq   t5, t5, resume     # 冷 BTB：预测 nop，实际 taken",
              ("beq", T5, T5, "resume")])
    p.append(["  fdiv.d f7, f1, f1      # 落空路径：9 拍后写回（1.0/1.0 = 1.0，被冲刷）",
              fop(0x0D, F7, F1, F1)])
    p.append(["<label:resume>", "resume"])
    p.append(["  fadd.d f7, f1, f1      # 复用被释放的 preg → 2.0",
              fop(0x01, F7, F1, F1)])
    p.append(["  fadd.d f9, f1, f7      # flush 之后新发：1.0+2.0 = 3.0",
              fop(0x01, F9, F1, F7)])
    p.append(["  addi  t5, x0, 0", gs.i_type(0x13, T5, 0b000, X0, 0)])
    for i in range(48):
        p.append(["  addi  t5, t5, 0         # 延迟链 %0d（让落空 FDIV 的迟到写回落地）" % i,
                  gs.i_type(0x13, T5, 0b000, T5, 0)])
    p.append(["  fsd   f7, 8(t0)", fsd(F7, T0, 8)])
    p.append(["  ld    t1, 8(t0)", gs.i_type(OP_LOAD, T1, 0b011, T0, 8)])
    for w in li_any(T2, D_2):
        p.append(["  li    t2, 2.0", w])
    p.append(["  bne   t1, t2, fail       # f7 = 2.0（不是被冲刷 FDIV 的 1.0）?",
              ("branch", T1, T2, "fail")])
    p.append(["  fsd   f9, 16(t0)", fsd(F9, T0, 16)])
    p.append(["  ld    t1, 16(t0)", gs.i_type(OP_LOAD, T1, 0b011, T0, 16)])
    for w in li_any(T2, D_3):
        p.append(["  li    t2, 3.0", w])
    p.append(["  bne   t1, t2, fail       # flush 之后新发的 FP 操作照常写回 ?",
              ("branch", T1, T2, "fail")])

    _emit_epilogue(p)
    return _assemble(p)


CASES = {
    "fp": build_fp,
    "cmp": build_cmp,
    "i2f": build_i2f,
    "dual-fld": build_dual_fld,
    "rvc-fp": build_rvc_fp,
    "f0-dst": build_f0_dst,
    "flush": build_flush,
}


def build_program(case="fp"):
    return CASES[case]()


def main():
    ap = argparse.ArgumentParser(description="生成 core 级 FP 定向自检 ELF")
    ap.add_argument("--out", required=True, help="输出 ELF 路径")
    ap.add_argument("--case", default="fp", choices=sorted(CASES), help="定向用例")
    ap.add_argument("--listing", action="store_true", help="打印反汇编清单")
    args = ap.parse_args()

    words, listing = build_program(args.case)
    if args.listing:
        pc = BASE
        for w, txt in listing:
            if w is None:
                print(txt)
            else:
                print("  %08x: %08x    %s" % (pc, w, txt))
                pc += 4
    blob = gs.build_elf(words)
    with open(args.out, "wb") as f:
        f.write(blob)
    print("fp selftest ELF: %s (%d bytes, %d instructions, entry=0x%08x, tohost=0x%08x)"
          % (args.out, len(blob), len(words), BASE, TOHOST))
    return 0


if __name__ == "__main__":
    sys.exit(main())
