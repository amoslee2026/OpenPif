# =============================================================================
# m3_core_cov.S —— openpif_core / openpif_csr 残留未覆盖行的定向补洞用例（D-24）
#
# 目的：按**功能机制**把 D-24 清单里 core 分片（openpif_core.sv / openpif_csr.sv）
# 的未覆盖行打掉；每段在同目录 README.md 的「机制 → 触发条件 → RTL 位置」表里
# 有对应说明，段内的 `bne s7, t0, err_*` 是该机制的行为断言。
#
#   A. 译码级非法编码（每条 cause 2，mtval = 本指令编码）：
#      A.1 JALR funct3≠000                    （core 的 OPCODE_JALR else 分支）
#      A.2 OP-IMM funct3=001 但 funct6≠0      （SLLI 的 funct6 校验 else 分支）
#      A.3 OP-IMM-32 funct3=001 但 funct7≠0   （SLLIW 的 funct7 校验 else 分支）
#      A.4 MISC-MEM funct3∉{000,001}          （FENCE/FENCE.I 之外的保留编码）
#      A.5 SRET 编码里 rd≠0                   （SYSTEM 0x102 的 rs1/rd 必须为 0）
#      A.6 MRET 编码里 rs1≠0                  （SYSTEM 0x302 的 rs1/rd 必须为 0）
#   B. M 态计数器 CSR 读：mcycle(0xB00) / minstret(0xB02) 走 CSR 读数据通路
#      （rd=x0：写回被丢弃，但读通路与 ISS 的计数器语义不进入对拍字段）。
#   C. M 级中断仲裁第一遍（未降级）：STIP/SEIP 由 mip/sip 软件位注入；
#      LCOFI(13) 的 mip 位是**只读能力位**，改由 PMU 溢出置起
#      （mcycle 写满 + mxstatus.OFINT → cyc_ovf → lcofi_sticky →
#      rtl/csr/openpif_csr.sv:409/678-682）→ mcause = 0x8000_0000_0000_000d。
#      2026-11-26 更正：旧版用 `csrs mip, 0x2000` 注入 LCOFI，RTL 根本不接受
#      （MIP_SW_WMASK 不含 bit13），用例必 FAIL。
#   D. S 级中断仲裁第二遍（已降级）：同一批源在 S 态响应 →
#      scause = 0x8000_0000_0000_000{9,5,13}。LCOFI 的 arm（mcycle/mxstatus）
#      只能在 M 态做：S 态 ecall → M arm → mret 回 S 取中断 → 再 ecall 回 M 清
#      sticky（见 s_phase3 / m_ecall_3 / m_ecall_4）。
#   E. WFI 在 S 态且 mstatus.TW=1 → 非法指令（cause 2，stval = 0x10500073）。
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|err → FAIL（err 见 ERR_*）。
#
# @spec-ref spec/ip/exceptions.md §1.3（cause 编码）、§2.5（mtval）
# @spec-ref spec/ip/csr.md §2.1（M 模式 CSR 集）、§3.1（mip 软件可写位）
# @spec-ref 设计计划文档 coverage_waivers（未随仓分发） §3.2（本分片的 waiver 条目）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .equ ERR_CAUSE, 1
    .equ ERR_TVAL,  2
    .equ ERR_INT,   3
    .equ ERR_CNT,   4

# =============================================================================
# M 态启动
# =============================================================================
_start:
    li      tp, SIG_BASE
    li      s11, 0                  # M 态陷阱计数
    li      s5, 0                   # S 态陷阱计数
    li      s4, 0                   # 当前注入的 mip/sip 位（handler 用它清 pending）
    li      s7, 0                   # 最近一次陷阱 cause
    li      s6, 0                   # 最近一次陷阱 tval
    li      s8, 0                   # ecall 阶段号
    li      s9, 1                   # s9 = 0x8000_0000_0000_000d（S 侧 LCOFI scause）
    slli    s9, s9, 63
    addi    s9, s9, 13

    la      t0, m_handler
    csrw    mtvec, t0
    la      t0, s_handler
    csrw    stvec, t0

    # 中断状态清零（mip 只能清软件可写位，其余由外部引脚驱动=0）
    csrw    mip, zero
    csrw    mie, zero
    csrw    mideleg, zero
    csrw    medeleg, zero

    # ---- PMP：entry1 = TOR [0, 4GiB) RWX（S/U 放行；无匹配表项时 S/U 全拒）----
    csrw    pmpaddr0, zero
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0x0f00              # e0=OFF, e1=TOR|RWX
    csrw    pmpcfg0, t0

    # =========================================================================
    # A. 译码级非法编码（每条 cause 2、mtval = 本指令编码）
    # =========================================================================
    .word   0x00009067              # A.1 JALR funct3=001
    li      t0, 2
    bne     s7, t0, err_cause
    li      t0, 0x00009067
    bne     s6, t0, err_tval
    sd      s6, 16(tp)              # w2 = 0x00009067

    .word   0x20029513              # A.2 SLLI funct6=001000（非 0）
    li      t0, 2
    bne     s7, t0, err_cause
    li      t0, 0x20029513
    bne     s6, t0, err_tval
    sd      s6, 24(tp)              # w3 = 0x20029513

    .word   0x4002951b              # A.3 SLLIW funct7=0100000（非 0）
    li      t0, 2
    bne     s7, t0, err_cause
    li      t0, 0x4002951b
    bne     s6, t0, err_tval
    sd      s6, 32(tp)              # w4 = 0x4002951b

    .word   0x0000300f              # A.4 MISC-MEM funct3=011（保留）
    li      t0, 2
    bne     s7, t0, err_cause
    li      t0, 0x0000300f
    bne     s6, t0, err_tval
    sd      s6, 40(tp)              # w5 = 0x0000300f

    .word   0x102000f3              # A.5 SRET rd=1（rd/rs1 必须为 0）
    li      t0, 2
    bne     s7, t0, err_cause
    li      t0, 0x102000f3
    bne     s6, t0, err_tval
    sd      s6, 48(tp)              # w6 = 0x102000f3

    .word   0x30208073              # A.6 MRET rs1=1（rd/rs1 必须为 0）
    li      t0, 2
    bne     s7, t0, err_cause
    li      t0, 0x30208073
    bne     s6, t0, err_tval
    sd      s6, 56(tp)              # w7 = 0x30208073

    li      t0, 6
    bne     s11, t0, err_cnt
    sd      s11, 0(tp)              # w0 = 6（A 段陷阱数）
    sd      s7, 8(tp)               # w1 = 2（A 段最后一条 cause）

    # =========================================================================
    # B. 计数器 CSR 读通路（mcycle / minstret；rd=x0 不留写回）
    # =========================================================================
    csrrs   x0, 0xb00, x0           # mcycle
    csrrs   x0, 0xb02, x0           # minstret

    # =========================================================================
    # C. M 级中断（mstatus.MIE=1、mideleg=0 → 未降级，进 M）
    # =========================================================================
    li      t0, 8                   # mstatus.MIE
    csrs    mstatus, t0

    # ---- C.1 STIP(bit5) ----
    li      s4, 0x20
    li      t0, 0x20
    csrs    mie, t0
    csrs    mip, s4
    nop
    nop
    nop
    nop
    li      t0, 1
    slli    t0, t0, 63
    addi    t0, t0, 5               # 0x8000_0000_0000_0005
    bne     s7, t0, err_int
    sd      s7, 64(tp)              # w8
    csrc    mie, s4

    # ---- C.2 SEIP(bit9) ----
    li      s4, 0x200
    li      t0, 0x200
    csrs    mie, t0
    csrs    mip, s4
    nop
    nop
    nop
    nop
    li      t0, 1
    slli    t0, t0, 63
    addi    t0, t0, 9               # 0x8000_0000_0000_0009
    bne     s7, t0, err_int
    sd      s7, 72(tp)              # w9
    csrc    mie, s4

    # ---- C.3 LCOFI(bit13)：mip[13] 是**只读能力位**，csrs 软件写不进 ----
    #   rtl/csr/openpif_csr.sv:409  mip_comb[IRQ_LCOFI] = i_irq_src[13] | lcofi_sticky_q
    #   （MIP_SW_WMASK 只含 SSIP/STIP/SEIP，:918 的清除口是「写 mhpmevent3..31」）。
    #   该位只能由 PMU 溢出置起（:678-682 cyc_ovf/hpm_ovf/ins_ovf → o_lcofi）。
    #   这里用 mcycle 溢出（最确定）：mcycle 写满 + mxstatus.OFINT → 下一拍
    #   cyc_ovf → lcofi_sticky → mip[13]。handler 在 m_int 里写 mhpmevent3 清 sticky。
    li      s4, 0x2000
    li      t0, 0x100               # mxstatus.OFINT（csr pkg MX_OFINT=8）
    csrs    mxstatus, t0
    li      t0, -1
    csrw    mcycle, t0              # 0xB00 = 0xFFFF_FFFF_FFFF_FFFF
    li      t0, 0x2000
    csrs    mie, t0
    nop
    nop
    nop
    nop
    li      t0, 1
    slli    t0, t0, 63
    addi    t0, t0, 13              # 0x8000_0000_0000_000d
    bne     s7, t0, err_int
    sd      s7, 80(tp)              # w10
    csrc    mie, s4

    # =========================================================================
    # D. 降级到 S 的三个源（M 态不响应；S 态 SIE=1 时在第二遍仲裁里响应）
    # =========================================================================
    li      t0, 0x2220              # mideleg = STIP(5)|SEIP(9)|LCOFI(13)
    csrw    mideleg, t0
    li      t0, 0x2220
    csrs    mie, t0
    li      t0, 0x80                # mstatus.MPIE = 1
    csrs    mstatus, t0
    li      t0, 0x1800              # MPP = 0
    csrc    mstatus, t0
    li      t0, 0x800               # MPP = S(1)
    csrs    mstatus, t0
    la      t0, s_phase1
    csrw    mepc, t0
    li      s8, 1
    mret

    .balign 4
s_phase1:
    li      t0, 2
    csrs    sstatus, t0             # sstatus.SIE = 1

    # ---- D.1 SEI(bit9) ----
    li      s4, 0x200
    csrs    sip, s4
    nop
    nop
    nop
    nop
    li      t0, 1
    slli    t0, t0, 63
    addi    t0, t0, 9
    bne     s7, t0, err_int
    sd      s7, 88(tp)              # w11

    # ---- D.2 STI(bit5) ----
    li      s4, 0x20
    csrs    sip, s4
    nop
    nop
    nop
    nop
    li      t0, 1
    slli    t0, t0, 63
    addi    t0, t0, 5
    bne     s7, t0, err_int
    sd      s7, 96(tp)              # w12

    # ---- D.3 LCOFI(bit13) ----
    #   同 C.3：mip[13] 只能由 PMU 溢出置起，而 mcycle/mxstatus/mhpmevent 都是
    #   M-only CSR，S 态无法自造 pending。故 S 态 ecall 回 M（s8=3）后由 M 侧
    #   arm，再 mret 进 s_phase3；S 态 SIE=1 时取到 cause 13，S handler 记下
    #   scause 后 ecall 回 M（s8=4）清 sticky 并断言。
    ecall                           # → M（s8=3：arm LCOFI 后回 S）

    .balign 4
s_phase3:
    j       s_phase3                # 等 LCOFI（SIE=1）；handler 取到后走 ecall 离开

# =============================================================================
# E. WFI + mstatus.TW=1（S 态）→ 非法指令
# =============================================================================
    .balign 4
m_tw_phase:
    li      t0, 0x200000            # mstatus.TW
    csrs    mstatus, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800               # MPP = S
    csrs    mstatus, t0
    la      t0, s_phase2
    csrw    mepc, t0
    li      s8, 2
    mret

    .balign 4
s_phase2:
    wfi                             # TW=1 且非 M 态 → cause 2
    li      t0, 2
    bne     s7, t0, err_cause
    li      t0, 0x10500073
    bne     s6, t0, err_tval
    sd      s7, 112(tp)             # w14 = 2
    sd      s6, 120(tp)             # w15 = 0x10500073
    ecall                           # → M（s8==2）

# =============================================================================
# M 态收尾：PASS
# =============================================================================
    .balign 4
m_cont:
    li      t0, 0x200000            # 清 TW
    csrc    mstatus, t0

    # ---- F. CMO 与后台写回并发：把 L1D 的写回队列压在 L2 的 L1D 口上 ----
    li      t0, 0x400000            # mxstatus.CUSTISAEE = 1（XT 门控）
    csrs    mxstatus, t0
    li      a0, 0x80010000          # PA[6]=0 → L2 bank0
    li      a1, 0x80010040          # PA[6]=1 → L2 bank1
    li      t1, 0x1111
    sd      t1, 0(a0)               # 制造脏行 + 写回队列积压
    sd      t1, 64(a0)
    sd      t1, 128(a0)
    sd      t1, 192(a0)
    sd      t1, 0(a1)
    sd      t1, 64(a1)
    sd      t1, 128(a1)
    sd      t1, 192(a1)
    .word   0x02b5000b              # th.dcache.cipa a0（单行 clean+inv，含 L2）
    .word   0x02b5800b              # th.dcache.cipa a1

    li      t0, TOHOST
    sd      zero, 8(t0)             # 先把同一行的慢路径走完
    ld      t2, 0(t0)
    li      t3, 32
8:  addi    t3, t3, -1
    bnez    t3, 8b
    li      t1, 1
    sd      t1, 0(t0)
5:  j       5b

# =============================================================================
# 错误出口：tohost = (1<<16) | code
# =============================================================================
    .balign 4
err_cause:      li a0, ERR_CAUSE
    j   err_exit
err_tval:       li a0, ERR_TVAL
    j   err_exit
err_int:        li a0, ERR_INT
    j   err_exit
err_cnt:        li a0, ERR_CNT
    j   err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
6:  j       6b

# =============================================================================
# M 态陷阱入口
#   cause 9（S 态 ecall）：按 s8 阶段号回到 m_tw_phase / m_cont
#   bit63=1（中断）：清注入位后原地 mret（mepc 已是下一条指令）
#   其余（非法指令）：记录后跳过 4 字节
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    csrr    t4, mtval
    mv      s7, t5
    mv      s6, t4
    addi    s11, s11, 1
    bltz    t5, m_int
    li      t0, 9
    beq     t5, t0, m_ecall_done
    addi    t6, t6, 4
    csrw    mepc, t6
    mret
m_int:
    # LCOFI 是**只读** pending（mip[13]），csrc 写不掉；RTL 的清零口是写
    # mhpmevent3..31（rtl/csr/openpif_csr.sv:916-918）⇒ 顺便清 hpm_of_q。
    # 两条都**不用临时寄存器**（中断可能落在主程序的算术序列中间；用 t0 判断
    # 会破坏被中断点的 t0 —— 实测就是这么假失败一次的）。
    csrc    mip, s4
    csrw    0x323, zero
    mret
m_ecall_done:
    li      t0, 1
    beq     s8, t0, m_ecall_1
    li      t0, 2
    beq     s8, t0, m_ecall_2
    li      t0, 3
    beq     s8, t0, m_ecall_3
    li      t0, 4
    beq     s8, t0, m_ecall_4
    j       err_cause
m_ecall_1:
    la      t0, m_tw_phase
    j       m_enter
m_ecall_2:
    la      t0, m_cont
    j       m_enter
# D.3 上半：arm LCOFI（S 态不能写 mcycle/mxstatus/mhpmevent）后 mret 回 S
m_ecall_3:
    li      t0, 0x100               # mxstatus.OFINT
    csrs    mxstatus, t0
    li      t0, -1
    csrw    mcycle, t0
    la      t0, s_phase3
    csrw    mepc, t0
    li      t0, 0x20                # mstatus.SPIE=1 ⇒ mret 进 S 时 SIE=1
    csrs    mstatus, t0
    li      t0, 0x1800
    csrc    mstatus, t0             # MPP = S
    li      t0, 0x800
    csrs    mstatus, t0
    mret
# D.3 下半：S 态已取到 LCOFI（S handler 把 scause 写进 w13），断言 + 清 sticky + 继续 E 段
m_ecall_4:
    ld      t4, 104(tp)             # S 侧写下的 scause
    li      t0, 1
    slli    t0, t0, 63
    addi    t0, t0, 13
    bne     t4, t0, err_int         # w13 已由 S handler 写好 = 0x8000_0000_0000_000d
    csrw    0x323, zero             # 写 mhpmevent3 清 lcofi_sticky
    la      t0, m_tw_phase
m_enter:
    csrw    mepc, t0
    li      t0, 0x1800              # MPP = M
    csrs    mstatus, t0
    mret

# =============================================================================
# S 态陷阱入口
#   bit63=1（中断）：s7 == s9 时是 LCOFI（pending 只读）⇒ 记 scause 后 ecall 回 M；
#                    其余（SEI/STI）：清 sip 注入位后 sret（sepc 已是下一条指令）
#   其余（非法指令）：记录后跳过 4 字节
#   注：handler 只用 t4/t5/t6（原有）+ 不新增任何临时寄存器 —— 中断可能落在
#       主程序的算术序列中间（t0 常被用作期望值）。
# =============================================================================
    .balign 4
s_handler:
    csrr    t5, scause
    csrr    t6, sepc
    csrr    t4, stval
    mv      s7, t5
    mv      s6, t4
    addi    s5, s5, 1
    bltz    t5, s_int
    addi    t6, t6, 4
    csrw    sepc, t6
    sret
s_int:
    # s9 是启动时装好的常数 0x8000_0000_0000_000d（LCOFI 的 scause）。
    # 这里**不能**用临时寄存器：中断可能落在主程序的算术序列中间。
    beq     s7, s9, s_lcofi
    csrc    sip, s4
    sret
s_lcofi:
    # LCOFI：pending 是只读的，sip 清不掉（再 sret 会立刻重陷）⇒ ecall 回 M 处理；
    # scause 直接落 signature（w13），避免占用任何寄存器。
    sd      s7, 104(tp)
    li      s8, 4
    ecall
