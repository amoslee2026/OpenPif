#=============================================================================
# m5_trig.S —— 硬件调试触发器（tselect/tdata1..3/tcontrol/mcontext）的 CSR 级用例
#
# 目的（UM 13.2 / 19.1.8 + GC-06）：
#   1) tselect / tdata1 / tdata2 / tdata3 / tcontrol / mcontext 六个地址存在，
#      可读写且互不别名；
#   2) tdata1 的**规范值**（type=mcontrol(2)、maskmax=6、m/s/u=1、execute=1、
#      action=breakpoint、match=equal）写入后原样读回——这是调试器下硬断点的
#      最小配置，也是 RTL 与 ISS（哑寄存器）能对拍的固定点；
#   3) tdata2（比较值）可读写：换选中号后写入新值能读回（单元间独立性由
#      verification/tb/unit/run_trigger_unit.sh 覆盖——ISS 的哑 tdata2 是单寄存器模型）；
#   4) tdata3 的 SSELECT/SVALUE 字段全宽保存（上下文匹配的配置面）；
#   5) tcontrol 只保存 MTE(bit3)/MPTE(bit7)，其它位读 0；
#   6) type=0（禁用）的触发器不产生任何调试请求：在它「本应命中」的 PC 上执行
#      指令后陷阱计数仍为 0。
#
# **与 ISS 对拍的范围**：ISS 把 tselect..tdata3 / tcontrol / mcontext 当哑寄存器
#   （`models/iss/internal/cpu/csr_defs.go:532-535` 的 registerDumbRange），因此本用例只写
#   「两个模型都原样保存」的值；**触发器的实际命中/触发链**由
#   `verification/tb/unit/run_trigger_unit.sh`（tb_openpif_trigger，77 checks）覆盖——ISS 没有
#   触发器语义，把那部分放进 directed 回归会让 signature 必失配。
#   tinfo 也不在本用例里读：RTL 回 0x100/0x111000，ISS 的哑 tinfo 回 0。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000 程序；0x80002000 signature（16 × 64 bit）；0x80001000 tohost
#
# @spec-ref: spec/ip/debug.md §3（触发器寄存器与匹配语义）
# @spec-ref: plan/wiring_req/trigger.md（N_TRIG=4 / CHAIN_EN=1 的接线约定）
# @spec-ref: spec/design/mas_dm.md §10
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    # tdata1 规范值：type=2(mcontrol) | maskmax=6 | m|s|u | execute | match=equal
    #   0x20C0_0000_0000_005C
    .equ TD1_MC_CANON, 0x20C000000000005C
    # tdata1 禁用值：type=0 | maskmax=6（RTL 的 maskmax 是只读常量，读回也是这个值）
    .equ TD1_MC_OFF,   0x00C0000000000000

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0                   # direct
    li      s0, 0                       # trap 计数

    # ---------------------------------------------------------------------
    # 1) tselect 复位值 0 + 选中号可写可读（4 个单元）
    # ---------------------------------------------------------------------
    csrr    t1, 0x7a0
    sd      t1, 0(tp)                   # w0  = 0（复位）
    li      t0, 1
    csrw    0x7a0, t0
    csrr    t1, 0x7a0
    sd      t1, 8(tp)                   # w1  = 1
    li      t0, 2
    csrw    0x7a0, t0
    csrr    t1, 0x7a0
    sd      t1, 16(tp)                  # w2  = 2
    li      t0, 3
    csrw    0x7a0, t0
    csrr    t1, 0x7a0
    sd      t1, 24(tp)                  # w3  = 3

    # ---------------------------------------------------------------------
    # 2) 单元 0：tdata1/tdata2 规范值往返
    # ---------------------------------------------------------------------
    li      t0, 0
    csrw    0x7a0, t0
    li      t2, TD1_MC_CANON
    csrw    0x7a1, t2
    csrr    t1, 0x7a1
    sd      t1, 32(tp)                  # w4  = 0x20C0_0000_0000_005C
    li      t2, 0x0000000080000400
    csrw    0x7a2, t2
    csrr    t1, 0x7a2
    sd      t1, 40(tp)                  # w5  = 0x8000_0400

    # ---------------------------------------------------------------------
    # 3) 换选中号后 tdata2 仍可读写（值更新为新写入值）
    #    注：ISS 的哑 tdata2 是**单个**寄存器（选中号不参与寻址），所以这里
    #    不检查「单元间独立」——那由 verification/tb/unit/run_trigger_unit.sh 覆盖。
    # ---------------------------------------------------------------------
    li      t0, 1
    csrw    0x7a0, t0
    li      t2, 0x0000000080000500
    csrw    0x7a2, t2
    csrr    t1, 0x7a2
    sd      t1, 48(tp)                  # w6  = 0x8000_0500（写入值读回）
    li      t0, 0
    csrw    0x7a0, t0
    csrr    t1, 0x7a0
    sd      t1, 56(tp)                  # w7  = 0（tselect 回到单元 0）

    # ---------------------------------------------------------------------
    # 4) tdata3：SSELECT=1(SCONTEXT) + SVALUE=0xCAFE_1234 全宽往返
    #    tdata3 = (SVALUE << 2) | SSELECT
    # ---------------------------------------------------------------------
    li      t2, 0x000000032BF848D1
    csrw    0x7a3, t2
    csrr    t1, 0x7a3
    sd      t1, 64(tp)                  # w8  = 0x0000_0003_2BF8_48D1

    # ---------------------------------------------------------------------
    # 5) tcontrol：只保存 MTE(bit3)/MPTE(bit7)
    # ---------------------------------------------------------------------
    li      t2, 0x88
    csrw    0x7a5, t2
    csrr    t1, 0x7a5
    sd      t1, 72(tp)                  # w9  = 0x88
    csrw    0x7a5, zero                 # 还原（不影响后续）

    # ---------------------------------------------------------------------
    # 6) mcontext 全宽往返
    # ---------------------------------------------------------------------
    li      t2, 0x00000000C0FFEE11
    csrw    0x7a8, t2
    csrr    t1, 0x7a8
    sd      t1, 80(tp)                  # w10 = 0x0000_0000_C0FF_EE11

    # ---------------------------------------------------------------------
    # 7) 禁用（type=0）的触发器不产生调试请求
    #    tdata2 指向 .Lprobe；执行到 .Lprobe 时若触发器误命中会 trap。
    # ---------------------------------------------------------------------
    li      t0, 0
    csrw    0x7a0, t0
    li      t2, TD1_MC_OFF
    csrw    0x7a1, t2
    csrr    t1, 0x7a1
    sd      t1, 88(tp)                  # w11 = 0x00C0_0000_0000_0000
    la      t2, .Lprobe
    csrw    0x7a2, t2
    csrr    t1, 0x7a2
    sd      t1, 96(tp)                  # w12 = .Lprobe 的地址

.Lprobe:
    nop
    nop
    sd      s0, 104(tp)                 # w13 = trap 计数（必须 0）
    bnez    s0, .Lfail

    # ---------------------------------------------------------------------
    # 8) 收尾：tselect 仍为 0、放置固定常量便于人工对照
    # ---------------------------------------------------------------------
    csrr    t1, 0x7a0
    sd      t1, 112(tp)                 # w14 = 0
    li      t1, 0x5A5A5A5A5A5A5A5A
    sd      t1, 120(tp)                 # w15 = 0x5A5A_5A5A_5A5A_5A5A

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

.Lfail:
    li      t0, TOHOST
    li      t1, 0x10000
    or      t1, t1, s0
    sd      t1, 0(t0)
2:  j       2b

# ---------------------------------------------------------------------------
# M 态 trap handler：记录计数并跳过 4 字节故障指令（本用例期望它一次都不进）
# ---------------------------------------------------------------------------
m_trap:
    addi    s0, s0, 1
    csrr    t0, mepc
    addi    t0, t0, 4
    csrw    mepc, t0
    mret
