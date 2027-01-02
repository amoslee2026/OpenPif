#=============================================================================
# m2_nanbox.S —— 浮点源操作数 NaN-boxing 输入检查（RISC-V F 规范 §2.2）
#
# 规则（本用例的唯一被测语义）：
#   把 FPR 当**窄格式**（S = 32 bit / H = 16 bit）浮点源操作数读取时，若填充区
#   （single 的 f[63:32]、half 的 f[63:16]）不是全 1，则该操作数按**规范 qNaN**
#   解释，而不是保留原值、也不是非法指令。规范 qNaN 是 quiet NaN，因此不置 NV。
#   豁免：FMV.X.W / FMV.X.H（原样搬低位）、FSW / FSH（原样写低位，不解释）。
#
# 本核不实现 D（assumptions A-17），**`fld` 是非法指令**，因此不能用它构造
# 任意 64-bit 图案；本核可达到的“非 NaN-box FPR”有两条：
#   (a) 从未写过的 FPR（复位值 0 → 高位全 0，非全 1）—— 单/半精度都违规；
#   (b) 正确装箱的 **single** 值被当作 **half** 读（其 [63:16] 不是全 1）——
#       完全不依赖复位值，是 ISA 内合法可达的状态。
# 两条通路都在本用例里覆盖。(a) 依赖 FPR 复位值 0，与 rtl/core 的 `fpr_q`
# 复位、ISS `Core.F` 零初始化一致（见 README「使用约束」）。
#
# 覆盖点：
#   1) (a) single 违规 → fadd.s → 0x7FC0_0000，NV=0（w0/w1）
#   2) FMV.X.W 豁免：非装箱 FPR 原样返回低 32 bit（w2）
#   3) (a) half 违规 → fadd.h → 0x7E00，NV=0（w3/w4）
#   4) 正向对照：正确装箱的 single/half 仍正常参与运算（w5/w6）——
#      防止 unbox 过度（把合法值也替换成 NaN）
#   5) (b) 装箱 single 读作 half 违规 → fadd.h → 0x7E00（w7，不依赖复位值）
#   6) 转换类：源格式与指令 fmt 相反，unbox 宽度取**源**格式
#      FCVT.S.H（源 half，w8）/ FCVT.H.S（源 single，w9）
#   7) FSW 豁免：非装箱 FPR 的低 32 bit 原样写内存（w11）
#   8) 比较类同样读 unbox 后的规范 NaN：feq.s(NaN,NaN)=0 且不置 NV（w12）
#   9) w13 汇总 FS 与陷阱计数；w14 第二个源为非装箱（src2 通路）；w15 fflags
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS）
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的 `riscv64-unknown-elf-gcc`）+ 本仓 ISS）：
#   cd verification/testcases/directed/m2_nanbox && ./build.sh
#
# @spec-ref: spec/ip/isa.md#2.1（浮点指令表 / NaN-boxing）
# @spec-ref: spec/design/mas_backend.md#3.3（数据格式与装箱）
# @spec-ref: spec/design/assumptions.md#A-17（不实现 D → 无 fld）
# @spec-ref: spec/design/iss_contract.md#4（退休 trace / lockstep）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0               # MODE=0（direct）
    li      s0, 0                   # 陷阱计数（handler 递增；本用例应为 0）

    # FS = Dirty(11)：本用例只关心数值语义，FS 状态机由 m2_fp 覆盖
    li      t0, 0x6000
    csrs    mstatus, t0

    # 装箱常数：f6 = 2.0（single，正确装箱）、f7 = 2.0h（half，正确装箱）
    li      t0, 0x40000000
    fmv.w.x f6, t0
    li      t0, 0x4000
    fmv.h.x f7, t0

    # f31 = **从未写过的 FPR**（复位 0）：[63:32] = 0 ≠ 全 1 → 非 NaN-box。
    # 本用例全程不得写 f31。

    # ---------------------------------------------------------------------
    # 1) 非装箱 single 源（f31）→ fadd.s → 规范 qNaN
    # ---------------------------------------------------------------------
    csrw    fflags, zero
    fadd.s  f2, f31, f6             # 操作数按 0x7FC0_0000 解释 → 结果 qNaN
    fmv.x.w t1, f2
    sd      t1, 0(tp)               # w0 = 0x0000_0000_7FC0_0000
    csrr    t2, fflags
    sd      t2, 8(tp)               # w1 = 0（qNaN 不置 NV）

    # 2) FMV.X.W 豁免：原样搬低 32 bit（不解释、不检查装箱）
    fmv.x.w t3, f31
    sd      t3, 16(tp)              # w2 = 0（不是 0x7FC0_0000）

    # ---------------------------------------------------------------------
    # 3) 非装箱 half 源（f31）→ fadd.h → 0x7E00，NV=0
    # ---------------------------------------------------------------------
    csrw    fflags, zero
    la      a1, scratch
    fadd.h  f4, f31, f7             # 操作数按 0x7E00 解释
    fsh     f4, 0(a1)
    lhu     t4, 0(a1)
    sd      t4, 24(tp)              # w3 = 0x7E00
    csrr    t2, fflags
    sd      t2, 32(tp)              # w4 = 0

    # ---------------------------------------------------------------------
    # 4) 正向对照：正确装箱的 FPR 不被替换
    # ---------------------------------------------------------------------
    la      a0, s_good
    flw     f8, 0(a0)               # 装箱 single 1.0（flw 自动装箱）
    fadd.s  f9, f8, f6              # 1.0 + 2.0 = 3.0
    fmv.x.w t5, f9
    sd      t5, 40(tp)              # w5 = 0x4040_0000

    la      a0, h_good
    flh     f10, 0(a0)              # 装箱 half 1.0h
    fadd.h  f11, f10, f7            # 1.0h + 2.0h = 3.0h
    fsh     f11, 0(a1)
    lhu     t6, 0(a1)
    sd      t6, 48(tp)              # w6 = 0x4200

    # ---------------------------------------------------------------------
    # 5) (b) 装箱 single 当作 half 读：f8 = 0xFFFF_FFFF_3F80_0000，
    #    其 [63:16] 不是全 1 → half 通路按规范 qNaN（不依赖复位值）
    # ---------------------------------------------------------------------
    fadd.h  f12, f8, f7
    fsh     f12, 0(a1)
    lhu     t4, 0(a1)
    sd      t4, 56(tp)              # w7 = 0x7E00

    # ---------------------------------------------------------------------
    # 6) 转换类：源格式与指令 fmt 相反，unbox 宽度取源格式
    #    FCVT.S.H：源 half（f8 的 [63:16] 非全 1）→ 规范 single NaN
    #    FCVT.H.S：源 single（f31 非装箱）→ 规范 half NaN
    # ---------------------------------------------------------------------
    fcvt.s.h f15, f8
    fmv.x.w t1, f15
    sd      t1, 64(tp)              # w8 = 0x7FC0_0000

    fcvt.h.s f17, f31
    fsh     f17, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 72(tp)              # w9 = 0x7E00
    csrr    t3, fflags
    sd      t3, 80(tp)              # w10 = 0（两个转换都不置 NV）

    # ---------------------------------------------------------------------
    # 7) FSW 豁免：非装箱 FPR（f31 = 0）的低 32 bit 原样写回
    # ---------------------------------------------------------------------
    fsw     f31, 0(a1)
    lw      t4, 0(a1)
    sd      t4, 88(tp)              # w11 = 0

    # ---------------------------------------------------------------------
    # 8) 比较类同样读 unbox 后的规范 NaN：feq(NaN,NaN)=0，且 qNaN 不置 NV
    # ---------------------------------------------------------------------
    csrw    fflags, zero
    feq.s   a2, f31, f31            # NaN ≠ NaN → 0
    csrr    t5, fflags              # 0
    slli    a2, a2, 8
    or      a2, a2, t5
    sd      a2, 96(tp)              # w12 = 0x00

    # ---------------------------------------------------------------------
    # 9) 第二个源为非装箱（src2 通路）+ 汇总
    # ---------------------------------------------------------------------
    fadd.s  f21, f6, f31            # 2.0 + canonical NaN → qNaN
    fmv.x.w t1, f21
    sd      t1, 112(tp)             # w14 = 0x7FC0_0000

    csrr    a3, mstatus
    srli    a3, a3, 13
    andi    a3, a3, 3               # FS 字段（应为 3 = Dirty）
    slli    a3, a3, 4
    or      a3, a3, s0              # | 陷阱计数（应为 0）
    sd      a3, 104(tp)             # w13 = 0x30

    csrr    t6, fflags
    sd      t6, 120(tp)             # w15 = 0

    # ---- 完成：tohost ← 1 ----
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

# ---------------------------------------------------------------------------
# M 态 trap handler（direct）：本用例不应触发任何陷阱；留着防止跑飞后
# 卡死，计数进 s0（>0 即失败，w13 可观测）。
# ---------------------------------------------------------------------------
m_trap:
    csrr    t0, mepc
    addi    s0, s0, 1
    addi    t0, t0, 4
    csrw    mepc, t0
    mret

#=============================================================================
# 数据：可写 scratch（源值全部来自 FPR，见上方 (a)/(b) 两条通路）
#=============================================================================
    .section .data
    .align  3
s_good:                             # 正确装箱的 single 1.0（flw 源）
    .word   0x3F800000
    .word   0xFFFFFFFF
h_good:                             # 正确装箱的 half 1.0h（flh 源）
    .hword  0x3C00
    .hword  0xFFFF

    .align  3
scratch:
    .dword  0
