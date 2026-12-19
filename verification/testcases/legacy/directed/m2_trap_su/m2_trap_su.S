#=============================================================================
# m2_trap_su.S —— OPENPIF M2 特权/异常/中断定向用例
#
# 目的（覆盖 M2 gate：特权态 + 异常/中断路径）：
#   1) M → S → U 的特权态切换（mret 用 MPP、sret 用 SPP）；
#   2) 异常委托 medeleg（U/S ecall 降级到 S）与非委托路径（S 态非法指令进 M）；
#   3) vectored mtvec/stvec：MODE=1 时异常仍走 BASE、中断走 BASE+4×cause；
#   4) mret 的 A-37 语义（MPP←U、MPRV 仅在新特权级低于 M 时清 0）；
#   5) sret 的 A-38 语义（SIE←SPIE、SPIE←1、SPP←0、按 SPP 恢复特权级）；
#   6) 中断注入与仲裁：M 态 SSI（csrs mip 自注入）与 S 态委托 SSI（csrs sip），
#      中断入口 mepc = 下一条未执行指令、mtval = 0、mcause.Interrupt = 1；
#   7) mstatus.TVM 拦截 S 态 sfence.vma；U 态 sfence.vma 恒非法；
#   8) 计数器授权链 mcounteren/scounteren（A-33：违规 → 非法指令）；
#   9) U 态访问 M CSR（mstatus）→ 非法指令。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x8000_2800  M trap 向量表（mtvec.BASE，vectored）
#   0x8000_2900  S trap 向量表（stvec.BASE，vectored）
#   0x80001000  tohost（写 1 = PASS）
#
# signature 期望（由 ISS 生成 expected.txt，逐字比对）：
#   w0  mret 返回 M 后的 mstatus（MPP=0、MPRV 保留 1）            —— A-37
#   w1  M 态 SSI 中断的 mcause（Interrupt|1）                     —— §1.2/§2.3
#   w2  M 态 SSI 中断的 mepc（下一条未执行指令）                  —— §5.3.2
#   w3  M 态 SSI 中断的 mtval（=0）                               —— §2.5
#   w4  M 态 ecall 的 mcause（11，异常走 BASE 而非矢量入口）      —— §2.2
#   w5  misa（含 F；A-32 常量）                                   —— 手册 §19.1.2.2
#   w6  S 态 delegated ecall 的 scause（9）                       —— §3.1
#   w7  S 异常入口的 sstatus（SPP=1、SPIE=0）                     —— §2.1
#   w8  sret 之后的 sstatus（SPP=0、SPIE=1）                      —— A-38
#   w9  S 态非法指令进 M 时的 mstatus（MPP=S、MPRV=0、SUM/MXR 保持）—— A-37
#   w10 TVM 拦截 sfence.vma 的 mcause（2）                        —— csr.md §3.2
#   w11 上条的 mtval（指令码 0x12000073）                         —— §2.5
#   w12 S 态委托 SSI 中断的 scause（Interrupt|1，走 stvec BASE+4）—— §5.3.2
#   w13 S 中断入口的 sstatus（SPP=1、SPIE=1、SIE=0）              —— §2.1
#   w14 U 态 delegated ecall 的 scause（8）                       —— §1.3
#   w15 陷阱计数打包 (M异常<<24)|(S异常<<16)|(M中断<<8)|S中断      —— 全流程
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的 `riscv64-unknown-elf-gcc`）+ 本仓 ISS）：
#   cd verification/testcases/directed/m2_trap_su && ./build.sh
#
# @spec-ref: spec/ip/csr.md#2.1–§2.3（M/S/U CSR）、#3.1–§3.2（权限/TVM）
# @spec-ref: spec/ip/exceptions.md#1.2–§1.4（中断 cause 与优先级）
# @spec-ref: spec/ip/exceptions.md#2.1–§2.5（trap 五步、矢量入口、mtval）
# @spec-ref: spec/ip/exceptions.md#3.1–§3.5（委托、mret、sret）
# @spec-ref: spec/design/assumptions.md#A-37/#A-38/#A-39/#A-97
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ MT_BASE,  0x80002800
    .equ ST_BASE,  0x80002900

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE

    # 陷阱计数器（只由 handler 递增，主流程不读写）
    li      s7, 0                   # S 中断次数
    li      s8, 0                   # M 中断次数
    li      s10, 0                  # S 异常次数（委托）
    li      s11, 0                  # M 异常次数

    # ---- 陷阱向量：MODE=1（vectored），异常走 BASE、中断走 BASE+4×cause ----
    li      t0, MT_BASE
    ori     t0, t0, 1
    csrw    mtvec, t0
    li      t0, ST_BASE
    ori     t0, t0, 1
    csrw    stvec, t0

    # ---- M 态配置 ----
    li      t0, 0xc0000             # mstatus.SUM(bit18) | MXR(bit19)
    csrs    mstatus, t0
    li      t0, 0x300               # medeleg = (1<<8)|(1<<9)：U/S ecall 委托
    csrw    medeleg, t0
    li      t0, 2                   # mie = SSIE（mideleg 暂为 0：Test B 走 M 态）
    csrw    mie, t0
    li      t0, 6                   # mcounteren = TM|IR（CY=0）
    csrw    mcounteren, t0
    li      t0, 2                   # scounteren = IR（TM=0）
    csrw    scounteren, t0
    li      t0, 0x100000            # mstatus.TVM(20) = 1（S 态 sfence 拦截）
    csrs    mstatus, t0

    # ---- PMP：entry1 = TOR 区间 [0, pmpaddr1<<2)，RWX 全放行 ----
    # R3S1 §6.4：无匹配表项时 S/U 访问一律拒绝；本核 M2 只存储 PMP 配置
    # （鉴权在 M3 的 MMU），ISS 侧带 PMP 模型，故两侧都需该配置才能下行到 S/U。
    li      t0, 0
    csrw    pmpaddr0, t0
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0xf00               # entry0=OFF，entry1=TOR|RWX
    csrw    pmpcfg0, t0

    # =====================================================================
    # Test A：mret 返回 M —— MPP 读回 0、MPRV 保留（A-37）
    # =====================================================================
    li      t0, 0x20000             # MPRV = 1
    csrs    mstatus, t0
    li      t0, 0x1800              # MPP = M(3)
    csrs    mstatus, t0
    la      t0, m_after_xret
    csrw    mepc, t0
    mret
m_after_xret:
    csrr    a0, mstatus
    sd      a0, 0(tp)               # w0

    # =====================================================================
    # Test B：M 态 SSI 中断（vectored → BASE+4）
    # =====================================================================
    li      t0, 8                   # mstatus.MIE = 1
    csrs    mstatus, t0
    li      t0, 2                   # mip.SSIP = 1 → 当拍取中断
    csrs    mip, t0
m_after_int:
    sd      t5, 8(tp)               # w1 = mcause
    sd      t6, 16(tp)              # w2 = mepc
    sd      t4, 24(tp)              # w3 = mtval

    # =====================================================================
    # Test C：M 态 ecall（cause 11；异常走 mtvec.BASE，不进矢量入口）
    # =====================================================================
    ecall
    sd      t5, 32(tp)              # w4 = mcause

    # =====================================================================
    # Test D：misa 常量（含 F 位）
    # =====================================================================
    csrr    a1, misa
    sd      a1, 40(tp)              # w5

    # =====================================================================
    # 委托 SSI 到 S，并验证 M 态不响应被降级的中断（exceptions.md §3.1）
    #   若错误地在 M 态响应，M 中断计数 s8 会增加 → w15 失配。
    # =====================================================================
    li      t0, 2
    csrw    mideleg, t0
    li      t0, 2
    csrs    mip, t0                 # SSIP 置位：M 态不响应（被降级）
    csrr    a3, mip                 # 读回应包含 bit1
    csrc    mip, t0                 # 清除，避免进 S 后立即中断

    # =====================================================================
    # 进入 S：mret(MPP=S)，同时把 MPRV=1 交给 mret 清除（A-37）
    # =====================================================================
    li      t0, 0x20000             # MPRV = 1（A-37 的清除条件是 MPP≠M）
    csrs    mstatus, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800              # MPP = S(1)
    csrs    mstatus, t0
    la      t0, s_phase1
    csrw    mepc, t0
    mret

s_phase1:
    # =====================================================================
    # Test F：S 态 delegated ecall（cause 9 → S 陷阱，sret 返回）
    # =====================================================================
    ecall
    sd      t5, 48(tp)              # w6 = scause
    sd      t3, 56(tp)              # w7 = sstatus（入口）
    csrr    a2, sstatus
    sd      a2, 64(tp)              # w8 = sret 之后的 sstatus

    # =====================================================================
    # Test G：S 态非法访问 M CSR（cause 2，未委托 → M 陷阱）
    #   同时验证 mret→S 已清除 MPRV，SUM/MXR 保持
    # =====================================================================
    csrr    x0, mstatus
    sd      t3, 72(tp)              # w9 = M 陷阱入口的 mstatus

    # =====================================================================
    # Test H：S 态 mstatus.TVM=1 → sfence.vma 非法
    # =====================================================================
    .word   0x12000073              # sfence.vma x0, x0
    sd      t5, 80(tp)              # w10 = mcause
    sd      t4, 88(tp)              # w11 = mtval

    # =====================================================================
    # Test H2：S 态计数器授权（mcounteren.CY=0 违规；TM/IR 允许）
    # =====================================================================
    csrr    x0, cycle               # 非法 → M 陷阱
    csrr    x0, time                # 合法（mcounteren.TM=1）
    csrr    x0, instret             # 合法（mcounteren.IR=1）

    # =====================================================================
    # Test I：S 态 delegated SSI 中断（stvec MODE=1 → BASE+4）
    # =====================================================================
    li      t0, 2
    csrs    sstatus, t0             # sstatus.SIE = 1
    li      t0, 2
    csrs    sip, t0                 # sip.SSIP = 1 → 当拍 S 中断
s_after_int:
    sd      t5, 96(tp)              # w12 = scause
    sd      t3, 104(tp)             # w13 = sstatus（入口）

    # =====================================================================
    # 进入 U：sret（SPP=0）
    # =====================================================================
    li      t0, 0x100
    csrc    sstatus, t0             # SPP = 0
    la      t0, u_phase1
    csrw    sepc, t0
    sret

u_phase1:
    # =====================================================================
    # Test K：U 态 delegated ecall（cause 8 → S 陷阱）
    # =====================================================================
    ecall
    sd      t5, 112(tp)             # w14 = scause

    # =====================================================================
    # Test L/M/N：U 态权限拒绝（均进 M 陷阱）
    # =====================================================================
    csrr    x0, mstatus             # U 访问 M CSR → 非法
    csrr    x0, cycle               # mcounteren.CY=0 → 非法
    csrr    x0, time                # scounteren.TM=0 → 非法
    csrr    x0, instret             # 合法（mcounteren.IR=scounteren.IR=1）
    .word   0x12000073              # U 态 sfence.vma → 非法

    # =====================================================================
    # rdtime 单调性（A-152）：两次 rdtime 必须严格递增
    #   RTL 的 time = TB 的 mtime 计数器（openpif_core.i_mtime），ISS 侧 = cycle；
    #   两侧**数值不同**，因此这里只断言「本平台内单调」，不把值写进 signature。
    #   反向自证：把 i_mtime 接 0 时 t0 == t1 == 0 → 走 err_rdtime → FAIL。
    # =====================================================================
    rdtime  t0
    rdtime  t1
    bgeu    t0, t1, err_rdtime
    bnez    t0, 1f
1:
    # 再隔若干条指令取一次，确认继续推进
    rdtime  t2
    bgeu    t1, t2, err_rdtime

    # =====================================================================
    # 陷阱计数打包 → w15
    # =====================================================================
    slli    t0, s11, 24
    slli    t1, s10, 16
    or      t0, t0, t1
    slli    t1, s8, 8
    or      t0, t0, t1
    or      t0, t0, s7
    sd      t0, 120(tp)

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

# rdtime 单调性失败出口（A-152）：tohost = (0x7e << 16) | 1
err_rdtime:
    li      t0, TOHOST
    li      t1, 0x7e0001
    sd      t1, 0(t0)
2:  j       2b

#=============================================================================
# 陷阱向量表（.handlers 段基址 = 0x8000_2800，见 link.ld）
#   入口统一用 4 字节 j 跳到远端的 body，保证 vectored 入口间距为 4。
#   handler 只使用 t0-t6 与陷阱计数器 s7/s8/s10/s11：
#     t5=mcause/scause  t6=mepc/sepc  t4=mtval/stval  t3=mstatus/sstatus
#=============================================================================
    .section .handlers,"ax",@progbits

    .balign 4
m_exc_entry:                        # 0x8000_2800：mtvec.BASE
    j       m_exc_body
    .org    0x4
m_int_entry:                        # 0x8000_1804：BASE + 4×1（SSI）
    j       m_int_body
    .org    0x100
s_exc_entry:                        # 0x8000_2900：stvec.BASE
    j       s_exc_body
    .org    0x104
s_int_entry:                        # 0x8000_1904：BASE + 4×1（SSI）
    j       s_int_body

    .org    0x200
m_exc_body:                         # M 同步异常：记录现场，跳过故障指令
    csrr    t5, mcause
    csrr    t6, mepc
    csrr    t4, mtval
    csrr    t3, mstatus
    addi    s11, s11, 1
    addi    t6, t6, 4
    csrw    mepc, t6
    mret

    .org    0x300
m_int_body:                         # M 中断：记录现场，清 SSIP 后 mret（不跳指令）
    csrr    t5, mcause
    csrr    t6, mepc
    csrr    t4, mtval
    csrr    t3, mstatus
    addi    s8, s8, 1
    li      t0, 2
    csrc    mip, t0
    mret

    .org    0x400
s_exc_body:                         # S 同步异常（委托）：记录现场，跳过故障指令
    csrr    t5, scause
    csrr    t6, sepc
    csrr    t4, stval
    csrr    t3, sstatus
    addi    s10, s10, 1
    addi    t6, t6, 4
    csrw    sepc, t6
    sret

    .org    0x500
s_int_body:                         # S 中断（委托）：记录现场，清 SSIP 后 sret
    csrr    t5, scause
    csrr    t6, sepc
    csrr    t4, stval
    csrr    t3, sstatus
    addi    s7, s7, 1
    li      t0, 2
    csrc    sip, t0
    sret
