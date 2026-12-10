#!/usr/bin/env python3
# =============================================================================
# m2_xpma —— 非对齐访存的「PMA 可达性」优先组合（**已修复，现为守门用例**）
#
# 2026-11-14：RTL 的 `ex_mem_split` 已并入 PMA 判据（首/末字节都查
#   `openpif_pma_so`），本用例由「分歧复现」转为守门：RESULT PASS + MATCH（545 拍）。
#   下文「已知分歧」的描述保留作背景（复现历史缺陷时仍可用：去掉那两条条件即回到 567/MISMATCH）。
#
# 问题：`mxstatus.MM=1` 时 RTL 把非对齐访问**拆成 beat** 发到总线上，但拆分判据
#   `ex_mem_split`（`rtl/core/openpif_core.sv` ≈ 2056 行）**只查 mm 与 AMO 属性，
#   不查 PMA**：
#       assign ex_mem_split = ex_mem_misaligned && csr_mmu_mm &&
#                             !openpif_amo_writes(...) && !openpif_amo_is_lr(...);
#   ⇒ 非对齐访问目标落在 **Device 段**（APB `0x1000_0000`、PLIC、CLINT…）时也会被
#   拆分并真的打到设备上。ISS 的做法相反（`models/iss/internal/cpu/core.go` 的
#   `unalignedAllowed()`）：只要有任一字节不在 RAM，就**拒绝拆分**并报地址非对齐
#   （cause 4/6）。
#
# 本用例的比较点（前三条是「拆分不能拖累后续 store」的护栏）：
#   sg[0] = 0x1111                  —— 拆分前的 store 必须落地
#   sg[1] = 0x2222                  —— RAM 内非对齐 load（MM=1，硬件拆分）之后的 store
#   sg[2] = 0x3333                  —— **Device 非对齐 load 之后**的 store
#   sg[3] = mcause                  —— ISS: 4；RTL 实测：0（**不 trap**）
#   sg[4] = mtval                   —— ISS: 0x1000_0001；RTL: 0
#   sg[5] = trap 次数               —— ISS: 1；RTL: 0
#
# 实测（2026-11-14，`missue-port`）：RTL **不报例外**，且 `[mmio]` 日志显示一条
#   `ld` 在 APB 上打出多次 `addr=0x10000000` / `0x10000008` 的**读**事务
#   ⇒ ①与 ISS golden 不一致；②对「读有副作用」的设备寄存器是错的。
#
# `.hex` 已入库（修复后）：本用例现在**进回归**，作为「非对齐不得打到设备」的守门用例。
#   复现：
#       bash verification/testcases/directed/m2_xpma/build.sh          # 生成 hex + ISS golden
#       bash utils/rtl_sim.sh --case m2_xpma --max-cycles 20000
#   修好之后把生成的 `m2_xpma.hex` 一并提交，本用例自动进入回归。
#
# @spec-ref: plan/missue_p2_map.md §5.3.19
# @spec-ref: plan/wiring/TrackE_idu.md（S1 面的改动请求在 §5.3.19 里）
# =============================================================================
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "common"))
from mini_asm import Asm, SIG_BASE, TOHOST, write_elf, write_hex  # noqa: E402


def build():
    a = Asm()

    a.label("_start")
    a.la("t0", "trap_handler")
    a.csrw("mtvec", "t0")
    a.la_abs("tp", SIG_BASE)
    a.li("s10", 0)                      # trap 计数
    a.li("t2", 0x8000)
    a.csrs("mxstatus", "t2")            # MM=1：硬件拆分非对齐访存（也是复位值）

    # ① 拆分前的一次 store：必须落地
    a.li("s0", 0x1111)
    a.sd("s0", 0, "tp")

    # ② RAM 内的非对齐 load（0x8000_0003）：MM=1 下应被拆分、不 trap
    a.la_abs("a1", 0x8000_0003)
    a.ld("a2", 0, "a1")
    a.li("s1", 0x2222)
    a.sd("s1", 8, "tp")

    # ③ Device（APB）段的非对齐 load：ISS 报 cause 4，RTL 目前**不报**
    a.la_abs("a3", 0x1000_0001)
    a.label("probe")
    a.ld("a4", 0, "a3")
    a.li("s2", 0x3333)
    a.sd("s2", 16, "tp")
    a.mv("s3", "t5")
    a.sd("s3", 24, "tp")                # mcause
    a.mv("s4", "t4")
    a.sd("s4", 32, "tp")                # mtval
    a.sd("s10", 40, "tp")               # trap 次数

    a.label("pass")
    a.la_abs("t0", TOHOST)
    a.li("t1", 1)
    a.sd("t1", 0, "t0")
    a.label("halt")
    a.jal("zero", "halt")

    a.label("trap_handler")
    a.csrr("t5", "mcause")
    a.csrr("t6", "mepc")
    a.csrr("t4", "mtval")
    a.csrr("t3", "mstatus")
    a.addi("s10", "s10", 1)
    a.addi("s11", "t6", 4)
    a.csrw("mepc", "s11")
    a.mret()

    return a.assemble(), a.labels


def main():
    words, labels = build()
    hexp = os.path.join(HERE, "m2_xpma.hex")
    elfp = os.path.join(HERE, "m2_xpma.elf")
    write_hex(words, hexp)
    write_elf(words, elfp)
    for k in sorted(labels):
        print("  %-14s 0x%08x" % (k, labels[k]))
    print("words: %d (%d B)" % (len(words), 4 * len(words)))
    print("wrote %s" % hexp)
    print("wrote %s" % elfp)


if __name__ == "__main__":
    main()
