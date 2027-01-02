#!/usr/bin/env python3
# =============================================================================
# m2_retire4_exc —— 4 槽退休窗内的精确异常（窗内第 2 条 = 非法指令）
#
# 被测结构（rtl/core/openpif_core.sv，P2-4g；spec/design/missue_4wide.md §5–§6）：
#   * 取指组 / 换名组 / ROB 分配都是 **4 宽**（`DECODE_W=4`），
#   * 退休窗 `RETIRE_W=4`、每拍实退上限 `RETIRE_MAX=3`，
#   * 例外只在 **EX0/MEM** 提交（旁路 ALU 槽 `may_trap=0`），`mepc/mcause/mtval`
#     必须来自**该条**指令。
#
# 构造（关键在 `.align(16)`：组包器按 16 B 块打包 ⇒ 下面 4 条落进同一个取指组，
# 也就在同一个 ROB 分配组里，退休时同处一个 4 槽窗口）：
#
#   grp+0x0  addi s6, x0, 0x5a     ← 槽 0：**必须退休**（s6=0x5a）
#   grp+0x4  .word 0xFFFFFFFF      ← 槽 1：非法指令（cause 2，mtval=0xFFFFFFFF）
#   grp+0x8  addi s7, x0, 0x7b     ← 槽 2：**不得退休**（s7 仍为 0）
#   grp+0xc  sd   s8, 0(s9)        ← 槽 3：**不得提交**（内存仍是哨兵 0x5A5A5A5A）
#
# 断言口径（全部是架构可见量，handler 在 **trap 入口那几条指令里**取样）：
#   sig[0] = s6      = 0x5a           ⇒ 异常**之前**的那条确实退休了
#   sig[1] = s7      = 0              ⇒ 异常**之后**的同组 ALU 不得写回
#   sig[2] = mem[DATA] = 0x5a5a5a5a   ⇒ 异常**之后**的同组 store 不得提交
#                                     （也钉住 SQ 作废：handler 的 ld 不得从已作废
#                                       的 store 槽转发到 0x0bad0bad）
#   sig[3] = mcause  = 2              ⇒ 非法指令
#   sig[4] = mtval   = 0xffffffff     ⇒ 原始指令字（不是 0、不是 mepc）
#   sig[5] = mepc    = grp+4          ⇒ 精确：异常指令自己的 PC
#   sig[6] = 进 handler 次数 = 1      ⇒ 没有反复 trap
#   sig[7] = 恢复标志 = 1，sig[8] = 0x123，sig[13] = 0x11223344（trap 后 store→load
#            往返）⇒ mret 之后流水/SQ 正常，不是死锁
#   sig[9..12] = 恢复后又读一遍 s6/s10/s7/内存 ⇒ 值与 trap 入口取样一致
#
# golden 生成：**Go ISS**（models/iss/cmd/openpifiss，ISA 参考模型，与 RTL 无关）跑同一个
#   hex/elf；`--check` 再用本文件里**手算的 ISA 语义表**逐字复核（见 EXPECT_*）。
#   两条独立路径一致才写 expected.txt ⇒ 不会把多发射的错序固化成金标准。
#
# @spec-ref spec/design/missue_4wide.md §5（冲刷规则）§6（退休窗）
# @spec-ref spec/ip/exceptions.md §2.1–§2.5（cause / 精确 trap / mtval）
# @spec-ref RISC-V Unpriv 2.1 §2.4（保留编码 → 非法指令）；R3S1 表 5.2（mtval）
# =============================================================================
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "common"))
from mini_asm import Asm, BASE, SIG_BASE, TOHOST, write_elf, write_hex  # noqa: E402

SENT      = 0x5A5A_5A5A      # 哨兵（<2^31 ⇒ li 零扩展，64 bit 里高 32 位是 0）
YOUNG_ST  = 0x0BAD_0BAD      # 「槽 3」store 的数据（<2^31，同上）
SLOT0_VAL = 0x5A             # 「槽 0」的值
SLOT2_VAL = 0x7B             # 「槽 2」的值（若被错误退休就会出现在 signature 上）
ILLEGAL   = 0xFFFF_FFFF      # 保留编码（opcode=0x7f）⇒ cause 2
DATA_ADDR = 0x8000_3008      # 「槽 3」store 目标 / 哨兵地址
RTT_VAL   = 0x1122_3344      # trap 之后的 store→load 往返值

N_SIG = 16                   # 16 × 64 bit = 0x80 B，与 --sig-range 一致


def build():
    a = Asm()

    a.label("_start")
    a.la_abs("tp", SIG_BASE)          # signature 基址
    a.la("t0", "trap_handler")
    a.csrw("mtvec", "t0")             # mtvec.MODE=0（direct）
    a.la_abs("s9", DATA_ADDR)         # 「槽 3」store 的目标地址
    a.li("a0", SENT)
    a.sd("a0", 0, "s9")               # 先把哨兵写进内存
    a.li("s8", YOUNG_ST)              # 「槽 3」store 的数据
    a.li("s6", 0)                     # 槽 0 的目的：先清零 ⇒ 0x5a 只能来自槽 0
    a.li("s7", 0)                     # 槽 2 的目的：先清零 ⇒ 非 0 即「被错误退休」
    a.li("s10", 0)                    # trap 计数

    # ---- ★ 4 条同组：16 B 对齐，组包器（openpif_ifu_grp）按 16 B 块打包 ----
    a.align(16)
    a.label("grp")
    a.addi("s6", "zero", SLOT0_VAL)   # 槽 0：必须退休
    a.label("grp_ill")
    a.word(ILLEGAL)                   # 槽 1：非法指令
    a.addi("s7", "zero", SLOT2_VAL)   # 槽 2：不得退休
    a.sd("s8", 0, "s9")               # 槽 3：不得提交
    a.label("after_grp")               # = grp + 16：handler 从这里恢复

    # ---- 恢复后的执行：证明 mret 之后流水/SQ 正常（不是死锁）----
    a.addi("s11", "zero", 1)
    a.sd("s11", 56, "tp")             # [7] 恢复标志
    a.li("a3", 0x123)
    a.sd("a3", 64, "tp")              # [8] trap 后 ALU 正常
    a.sd("s6", 72, "tp")              # [9] 恢复后 s6 仍是 0x5a（无回滚过度）
    a.sd("s10", 80, "tp")             # [10] 仍然只 trap 过 1 次
    a.sd("s7", 88, "tp")              # [11] 恢复后 s7 仍是 0（没被补执行）
    a.ld("a4", 0, "s9")
    a.sd("a4", 96, "tp")              # [12] 内存仍是哨兵
    a.li("a5", RTT_VAL)
    a.sd("a5", 16, "s9")              # 一次 trap 后的 store→load 往返
    a.ld("a6", 16, "s9")
    a.sd("a6", 104, "tp")             # [13] = 0x11223344
    a.sd("zero", 112, "tp")           # [14] 保留 0
    a.sd("zero", 120, "tp")           # [15] 保留 0

    a.label("pass")
    a.la_abs("t0", TOHOST)
    a.li("t1", 1)
    a.sd("t1", 0, "t0")               # tohost=1 ⇒ TB 打印 RESULT PASS
    a.label("halt")
    a.jal("zero", "halt")

    # ---- trap handler：**入口**就取样（此时异常之前的指令必已退休、之后的必无副作用）
    #   clobber：t3/t4/t5（mcause/mtval/mepc）、a2/a4/a6、s11。
    a.label("trap_handler")
    a.csrr("t3", "mcause")
    a.csrr("t4", "mtval")
    a.csrr("t5", "mepc")
    a.sd("s6", 0, "tp")               # [0] 槽 0 已退休
    a.sd("s7", 8, "tp")               # [1] 槽 2 未退休
    a.ld("a2", 0, "s9")
    a.sd("a2", 16, "tp")              # [2] 槽 3 未提交（且 ld 没从作废 SQ 槽转发）
    a.sd("t3", 24, "tp")              # [3] mcause
    a.sd("t4", 32, "tp")              # [4] mtval
    a.sd("t5", 40, "tp")              # [5] mepc
    a.addi("s10", "s10", 1)
    a.sd("s10", 48, "tp")             # [6] handler 进入次数
    a.la("s11", "after_grp")          # 越过同组后 3 条：它们已被冲刷，不得再执行
    a.csrw("mepc", "s11")
    a.mret()

    return a.assemble(), a.labels


def expect_words(labels):
    """ISA 语义手算表：下标 → 64 bit 期望值（--check 用它复核 ISS 输出）。"""
    exp = [0] * N_SIG
    exp[0] = SLOT0_VAL                # 槽 0 的 addi 退休了
    exp[1] = 0                        # 槽 2 的 addi 没退休
    exp[2] = SENT                     # 槽 3 的 sd 没提交
    exp[3] = 2                        # mcause = 非法指令
    exp[4] = ILLEGAL                  # mtval = 原始指令字
    exp[5] = labels["grp_ill"]        # mepc = 异常指令自己的 PC
    exp[6] = 1                        # 只进了一次 handler
    exp[7] = 1                        # 恢复标志
    exp[8] = 0x123                    # trap 后 ALU 正常
    exp[9] = SLOT0_VAL                # 恢复后 s6 不变
    exp[10] = 1                       # 恢复后 trap 次数仍是 1
    exp[11] = 0                       # 恢复后 s7 仍是 0
    exp[12] = SENT                    # 恢复后内存仍是哨兵
    exp[13] = RTT_VAL                 # trap 后 store→load 往返
    return exp


def words_of_sig(path):
    """signature 文件（每行一个 32 bit 字）→ 64 bit 数组（小端拼）。"""
    raw = [int(l.strip(), 16) for l in open(path) if l.strip()]
    b = b"".join(w.to_bytes(4, "little") for w in raw)
    return [int.from_bytes(b[i:i + 8], "little") for i in range(0, len(b), 8)]


def check(sig_path, labels):
    exp = expect_words(labels)
    got = words_of_sig(sig_path)
    bad = []
    for i, want in enumerate(exp):
        have = got[i] if i < len(got) else None
        if have != want:
            bad.append((i, want, have))
    print("%-4s %-18s %-18s %s" % ("sig", "手算期望", "ISS 实得", ""))
    for i, want in enumerate(exp):
        have = got[i] if i < len(got) else None
        mark = "OK" if have == want else "**MISMATCH**"
        print("%-4d 0x%016x 0x%016x %s" % (i, want, have or 0, mark))
    if bad:
        print("\n[FAIL] %d 处与 ISA 手算不一致：%s" % (len(bad), bad))
        return 1
    print("\n[OK] ISS 输出与 ISA 手算表 %d/%d 逐字一致" % (N_SIG, N_SIG))
    return 0


def main():
    argv = sys.argv[1:]
    words, labels = build()
    hexp = os.path.join(HERE, "m2_retire4_exc.hex")
    elfp = os.path.join(HERE, "m2_retire4_exc.elf")
    write_hex(words, hexp)
    write_elf(words, elfp)
    if not (labels["grp"] % 16 == 0 and labels["grp_ill"] == labels["grp"] + 4
            and labels["after_grp"] == labels["grp"] + 16):
        print("[FAIL] 组布局不对：grp=0x%x grp_ill=0x%x after=0x%x"
              % (labels["grp"], labels["grp_ill"], labels["after_grp"]), file=sys.stderr)
        return 2
    for k in sorted(labels):
        print("  %-12s 0x%08x" % (k, labels[k]))
    print("words: %d (%d B)" % (len(words), 4 * len(words)))
    print("wrote %s" % hexp)
    print("wrote %s" % elfp)
    if argv and argv[0] == "--check":
        if len(argv) != 2:
            print("usage: gen.py --check <signature.txt>", file=sys.stderr)
            return 2
        return check(argv[1], labels)
    return 0


if __name__ == "__main__":
    sys.exit(main())
