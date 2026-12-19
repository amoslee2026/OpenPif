#=============================================================================
# m5_prefetch.S —— OPENPIF 硬件预取 / 自适应写分配（AMR）的「功能可见性」定向用例
#
# 目的（验收口径：**预取与 AMR 不改变功能可见性**）：
#   硬件预取（L1D 8 通道 stride 预取、L2 指令/TLB 预取）与 L1 自适应写分配
#   （MHINT.AMR：连续多行 store 后按页关闭写分配）都是**纯性能**机制。它们在
#   ISS 侧没有模型（golden 只反映架构可见结果），在 RTL 侧一旦被接通，必须
#   满足「读回值逐字节不变、不产生任何异常」。本用例把这些访问模式固化成
#   directed 用例，接线波次（`rtl/cache/openpif_l1d_pf.sv` /
#   `rtl/l2/openpif_l2_cfg.sv` 进 core）之后同一份 golden 仍然必须 MATCH。
#
# 覆盖的访问模式：
#   1) 顺序写：同一 4KB 页内连续 64 条缓存行 store —— 触发 AMR「连续 4 行后
#      该页写不分配」，并让 8 通道预取器学到 stride=+1；
#   2) 顺序读回：逐行校验（值 + 累加和），预取命中与否不得影响数据；
#   3) 间隔访问：stride = 4 行的 16 次 store/load —— 触发间隔（stride）预取；
#   4) 反向访问：从最后一行倒序读回 —— 触发负 stride（反向）预取；
#   5) cacheop 后的重新检测：`th.dcache.cva`（按 VA 单行 clean，作用域含 L2）
#      期间 AMR/预取被冻结，操作完成后重新检测 —— 数据仍必须完整。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B，NC 窗口）
#   0x80001000  tohost（写 1 = PASS）
#   0x8000_4000  数据页 1（4 KB）
#   0x8000_5000  数据页 2（4 KB）
#
# signature（golden 由 ISS 生成 expected.txt，RTL 逐字比对）：
#   w0  顺序写/读回的累加和（= 2016 = 0x7E0）
#   w1  间隔（stride=4）访问的累加和（= 120 = 0x78）
#   w2  反向读回的累加和（= 2016 = 0x7E0）
#   w3  cacheop 后重新检测阶段的累加和（= 18400 = 0x47E0）
#   w4  trap 计数（0；任何 trap 都直接 FAIL）
#   w5  数据校验错误位图（0 = 全过；bit0..bit3 依阶段置位）
#   w6..w15  未使用（保持 0）
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的
# `riscv64-unknown-elf-gcc`）+ 本仓 ISS）：
#   cd verification/testcases/directed/m5_prefetch && ./build.sh
#
# @spec-ref: R3S1 §7.5.2（L1D 多通道数据预取，PDF p95 / printed p68）
# @spec-ref: R3S1 §7.5.3（L1 自适应写分配，PDF p96 / printed p69）
# @spec-ref: R3S1 §7.5.4（L2 指令/TLB 预取，PDF p96 / printed p69）
# @spec-ref: spec/design/mas_prefetch.md
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ DATA1,    0x80004000          # 4KB 页 1
    .equ DATA2,    0x80005000          # 4KB 页 2
    .equ LINES,    64                  # 每页 64 条 64B 行
    .equ FAIL_TRAP, ((1 << 16) | 2)    # 预取/AMR 触发异常即 FAIL

    # th.dcache.cva：custom-0 (0x0b) + funct3=0 + bits24:20=0x025 + rs1
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm
    .equ C_DCACHE_CVA, 0x025

    .section .text
    .globl _start
_start:
    li      tp, SIG_BASE
    la      x6, trap_handler
    csrw    mtvec, x6                 # MODE=0（direct）
    li      s4, 0                     # 数据校验错误位图
    li      s6, 0                     # 阶段 1 累加和
    li      s7, 0                     # 阶段 2 累加和
    li      s8, 0                     # 阶段 3 累加和
    li      s9, 0                     # 阶段 4 累加和

    # -------------------------------------------------------------------
    # 0) 打开厂商门控（mxstatus.CUSTISAEE = bit22），供阶段 4 的 CMO 使用
    # -------------------------------------------------------------------
    li      x14, 0x400000
    csrs    0x7c0, x14                 # mxstatus（工具链无该 CSR 名，用编号）

    # -------------------------------------------------------------------
    # 1) 顺序写：DATA1 的 64 条连续缓存行，每行写行号
    #    （连续 4 行之后 AMR 关闭该页写分配；stride=+1 建立预取通道）
    # -------------------------------------------------------------------
    li      t0, DATA1
    li      t1, 0
1:  sd      t1, 0(t0)
    addi    t0, t0, 64
    addi    t1, t1, 1
    li      t2, LINES
    bne     t1, t2, 1b

    # -------------------------------------------------------------------
    # 2) 顺序读回 + 逐行校验（预取/写不分配都不得改变读回值）
    # -------------------------------------------------------------------
    li      t0, DATA1
    li      t1, 0
2:  ld      t3, 0(t0)
    beq     t3, t1, 3f
    ori     s4, s4, 1                 # bit0：阶段 1 数据错误
3:  add     s6, s6, t3
    addi    t0, t0, 64
    addi    t1, t1, 1
    li      t2, LINES
    bne     t1, t2, 2b

    # -------------------------------------------------------------------
    # 3) 间隔访问：DATA2 上 stride = 4 行（256B）的写 + 读回
    #    （16 条流，间隔 4 行 ≤ 32 → 预取器的间隔预取范围）
    # -------------------------------------------------------------------
    li      t0, DATA2
    li      t1, 0
4:  sd      t1, 0(t0)
    addi    t0, t0, 256
    addi    t1, t1, 1
    li      t2, 16
    bne     t1, t2, 4b

    li      t0, DATA2
    li      t1, 0
5:  ld      t3, 0(t0)
    beq     t3, t1, 6f
    ori     s4, s4, 2                 # bit1：阶段 2 数据错误
6:  add     s7, s7, t3
    addi    t0, t0, 256
    addi    t1, t1, 1
    li      t2, 16
    bne     t1, t2, 5b

    # -------------------------------------------------------------------
    # 4) 反向读回 DATA1（行号 63 → 0）：负 stride 预取
    # -------------------------------------------------------------------
    li      t0, DATA1
    li      t4, (LINES - 1)
    slli    t5, t4, 6
    add     t0, t0, t5                # 最后一行
    li      t1, (LINES - 1)
7:  ld      t3, 0(t0)
    beq     t3, t1, 8f
    ori     s4, s4, 4                 # bit2：阶段 3 数据错误
8:  add     s8, s8, t3
    addi    t0, t0, -64
    addi    t1, t1, -1
    bgez    t1, 7b

    # -------------------------------------------------------------------
    # 5) cacheop（th.dcache.cva）：冻结/重新检测 AMR 与预取后数据仍完整
    #    先对整页做一次按 VA 的单行 clean（逐行），再重新顺序写/读回。
    # -------------------------------------------------------------------
    li      t0, DATA1
    li      t1, 0
9:  TH_CMO_RS1 C_DCACHE_CVA, 5        # rs1 = t0
    addi    t0, t0, 64
    addi    t1, t1, 1
    li      t2, LINES
    bne     t1, t2, 9b

    li      t0, DATA1
    li      t1, 0
10: addi    t3, t1, 256               # 新值 = 行号 + 0x100
    sd      t3, 0(t0)
    addi    t0, t0, 64
    addi    t1, t1, 1
    li      t2, LINES
    bne     t1, t2, 10b

    li      t0, DATA1
    li      t1, 0
11: ld      t3, 0(t0)
    addi    t6, t1, 256
    beq     t3, t6, 12f
    ori     s4, s4, 8                 # bit3：阶段 4 数据错误
12: add     s9, s9, t3
    addi    t0, t0, 64
    addi    t1, t1, 1
    li      t2, LINES
    bne     t1, t2, 11b

    # -------------------------------------------------------------------
    # 6) signature
    # -------------------------------------------------------------------
    sd      s6,   0(tp)               # w0 = 0x7E0
    sd      s7,   8(tp)               # w1 = 0x78
    sd      s8,  16(tp)               # w2 = 0x7E0
    sd      s9,  24(tp)               # w3 = 0x47E0
    sd      zero, 32(tp)              # w4 = trap 计数（有 trap 直接 FAIL）
    sd      s4,  40(tp)               # w5 = 数据校验错误位图（0）

    # -------------------------------------------------------------------
    # PASS
    # -------------------------------------------------------------------
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
20: j       20b

# ---------------------------------------------------------------------------
# trap handler：预取/AMR 接线后若把提示变成会出错的访存，会在这里被抓到。
# ---------------------------------------------------------------------------
    .balign 4
trap_handler:
    li      t0, TOHOST
    li      t1, FAIL_TRAP
    sd      t1, 0(t0)
21: j       21b
