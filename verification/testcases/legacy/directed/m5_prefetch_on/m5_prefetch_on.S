#=============================================================================
# m5_prefetch_on.S —— 在 MHINT 显式打开「数据预取 + 自适应写分配」后的功能可见性
#
# 与 m5_prefetch.S 的分工：
#   m5_prefetch.S     MHINT 保持复位值（DPLD=0、AMR=0），验证「关」时行为；
#   本用例            MHINT.DPLD=1、D_DIS=2（每流 8 行）、AMR=1，验证**打开**后
#                     预取/写不分配真的在跑，但架构可见结果逐字节不变。
#   两者共用同一套访问模式，golden 由 ISS 生成（ISS 把 MHINT 当哑寄存器，
#   写入不影响任何架构状态）→ 「打开硬件预取不改变功能」的可执行证据。
#
# MHINT 位（与 spec/design/mas_prefetch.md §3.1 一致；全部为推定值，待位图核准）：
#   bit2     DPLD     数据预取使能
#   bit3     AMR      自适应写分配
#   bit5     AMR2     保留（本实现不支持，写 1 无效果）
#   bit8     IPLD     指令预取使能（本用例不顺带验，见 m5_prefetch 的读路径）
#   bit14:13 D_DIS    每流预取行数：0→2、1→4、2→8、3→16
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B，NC 窗口）
#   0x80001000  tohost（写 1 = PASS）
#   0x8000_4000  数据页 1（4 KB，64 行）
#   0x8000_5000  数据页 2（4 KB，64 行）
#
# signature：
#   w0  顺序写/读回累加和（0..63 求和 = 2016 = 0x7E0）
#   w1  阶段错误位图：bit0 顺序、bit1 间隔、bit2 反向、bit3 关断后重读、
#       bit4 读缺失流
#   w2  间隔（stride=4 行）读回累加和（0..15 求和 = 120 = 0x78）
#   w3  反向读回累加和（= 2016 = 0x7E0）
#   w4  关断 MHINT 后重读累加和（= 2016 = 0x7E0）
#   w5  trap 计数（0；任何 trap 直接 FAIL）
#
# @spec-ref: R3S1 §7.5.2（L1D 多通道数据预取，PDF p95 / printed p68）
# @spec-ref: R3S1 §7.5.3（L1 自适应写分配，PDF p96 / printed p69）
# @spec-ref: spec/design/mas_prefetch.md §3.1（MHINT 位表）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ DATA1,    0x80004000          # 4KB 页 1
    .equ DATA2,    0x80005000          # 4KB 页 2
    .equ DATA3,    0x80006000          # 4KB 页 3（只读，制造 load miss 流）
    .equ LINES,    64
    .equ FAIL_TRAP, ((1 << 16) | 2)

    # MHINT：DPLD(2) + AMR(3) + D_DIS=2(14:13) = 0x4000 | 0x8 | 0x4
    .equ MHINT_ON,  0x400C
    .equ MHINT_OFF, 0x0

    .section .text
    .globl _start
_start:
    li      tp, SIG_BASE
    la      x6, trap_handler
    csrw    mtvec, x6                 # MODE=0（direct）
    li      s4, 0                     # 错误位图
    li      s6, 0                     # 顺序累加和
    li      s7, 0                     # 间隔累加和
    li      s8, 0                     # 反向累加和
    li      s9, 0                     # 关断后重读累加和
    li      s10, 0                    # trap 计数

    # -------------------------------------------------------------------
    # 0) 打开预取与自适应写分配（MHINT = 0x400C）
    # -------------------------------------------------------------------
    li      x14, MHINT_ON
    csrs    0x7c5, x14
    csrr    t3, 0x7c5                 # 读回：MHINT 必须能保存写入值
    sd      t3, 48(tp)                # w6

    # -------------------------------------------------------------------
    # 1) 顺序写 DATA1 的 64 行（连续 4 行后该页写不分配；stride=+1 建立通道）
    # -------------------------------------------------------------------
    li      t0, DATA1
    li      t1, 0
1:  sd      t1, 0(t0)
    addi    t0, t0, 64
    addi    t1, t1, 1
    li      t2, LINES
    bne     t1, t2, 1b

    # -------------------------------------------------------------------
    # 2) 顺序读回 + 逐行校验
    # -------------------------------------------------------------------
    li      t0, DATA1
    li      t1, 0
2:  ld      t3, 0(t0)
    beq     t3, t1, 3f
    ori     s4, s4, 1                 # bit0
3:  add     s6, s6, t3
    addi    t0, t0, 64
    addi    t1, t1, 1
    li      t2, LINES
    bne     t1, t2, 2b

    # -------------------------------------------------------------------
    # 3) 间隔访问 DATA2：stride = 4 行，16 次写 + 读回（stride 预取通道）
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
    ori     s4, s4, 2                 # bit1
6:  add     s7, s7, t3
    addi    t0, t0, 256
    addi    t1, t1, 1
    li      t2, 16
    bne     t1, t2, 5b

    # -------------------------------------------------------------------
    # 4) 反向读回 DATA1（63 → 0）：负 stride
    # -------------------------------------------------------------------
    li      t0, DATA1
    li      t1, (LINES - 1)
    slli    t5, t1, 6
    add     t0, t0, t5
7:  ld      t3, 0(t0)
    beq     t3, t1, 8f
    ori     s4, s4, 4                 # bit2
8:  add     s8, s8, t3
    addi    t0, t0, -64
    addi    t1, t1, -1
    bgez    t1, 7b

    # -------------------------------------------------------------------
    # 4b) DATA3（全新页）上的 stride = 4 行**读缺失**流：预取器在第 2 次
    #     同 stride 缺失后学习并开始发预取请求（本页未写过，读回必为 0）
    # -------------------------------------------------------------------
    li      t0, DATA3
    li      t1, 0
20: ld      t3, 0(t0)
    beq     t3, zero, 21f
    ori     s4, s4, 16                # bit4：缺失流数据错误
21: addi    t0, t0, 256
    addi    t1, t1, 1
    li      t2, 16
    bne     t1, t2, 20b

    # -------------------------------------------------------------------
    # 5) 关断预取/AMR（MHINT = 0）后重读：状态切换不得丢数据
    # -------------------------------------------------------------------
    li      x14, MHINT_OFF
    csrw    0x7c5, x14

    li      t0, DATA1
    li      t1, 0
9:  ld      t3, 0(t0)
    beq     t3, t1, 10f
    ori     s4, s4, 8                 # bit3
10: add     s9, s9, t3
    addi    t0, t0, 64
    addi    t1, t1, 1
    li      t2, LINES
    bne     t1, t2, 9b

    # -------------------------------------------------------------------
    # 6) signature + PASS
    # -------------------------------------------------------------------
    sd      s6,   0(tp)               # w0
    sd      s4,   8(tp)               # w1
    sd      s7,  16(tp)               # w2
    sd      s8,  24(tp)               # w3
    sd      s9,  32(tp)               # w4
    sd      s10, 40(tp)               # w5

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
11: j       11b

    .align 2
trap_handler:
    addi    s10, s10, 1               # trap 计数
    li      t0, TOHOST
    li      t1, FAIL_TRAP
    sd      t1, 0(t0)
12: j       12b
