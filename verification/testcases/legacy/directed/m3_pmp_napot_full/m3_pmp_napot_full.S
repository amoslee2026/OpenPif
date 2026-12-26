# =============================================================================
# m3_pmp_napot_full.S —— PMP NAPOT「pmpaddr 全 1 = 覆盖整个物理地址空间」
#
# 复现对象：A-146（spec/design/assumptions.md）。厂商 BootROM/OpenSBI 用
#   `pmpaddrN = -1` + `pmpcfgN = 0x1f` 给 S 态 domain 开整空间 RWX
#   （OpenSBI `pmp_set(log2len=XLEN)` 的落地形态）。若把「全 1」按表 6.8 末档
#   当成 Reserved（不匹配），S 态第一次取指就被 PMP 拒绝（mcause=1），
#   内核无法启动。本用例把「全 1 档 = 全空间」的**正反两面**钉住。
#
# 判据（期望值见 expected.txt，由 ISS 生成，逐字比对）：
#   P1 正例（pmpaddr0=-1, cfg=0x1f）：mret 进 S 后
#      ① S 态取指成功（能执行到 s_pos 并写下 w0）；
#      ② 远端 RAM 段 0x8008_0000 的 store/load 回读一致（w1）；
#      ③ 远端页 0x800F_F800 的 store/load 回读一致（w2）；
#      ④ 跳到 0x800F_F000（另一 4 KiB 页）**取指**执行远端的 ecall 桩（w3）。
#   N1（pmpaddr0=-1, cfg=0x18 = NAPOT 无 R/W/X）：S 态取指 MUST mcause=1，
#      mtval = 出错 PC（w4/w5）。
#   N2（entry0 = 4 KiB 窗口 RWX，entry1 = pmpaddr1=-1 + cfg=0x19 只有 R）：
#      更低编号的 entry0 放行代码页；entry1 覆盖全空间但只有 R →
#      远端 load 成功（w6）、远端 store MUST mcause=7，mtval=地址（w7/w8）。
#   C1 对照（pmpaddr0 = 4 KiB NAPOT，非全 1，RWX）：窗口内 store/load 成功（w9），
#      窗口外的取指/load/store 分别 MUST mcause=1/5/7（w10/w12/w13）——
#      证明不是「任何 NAPOT 都放行全空间」。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、ISS 一致；RAM 1 MiB @ 0x8000_0000）：
#   0x8000_0000  代码（本用例 .text 必须 < 0xE00，link.ld 有 ASSERT）
#   0x8000_0E00  窗口内的数据槽（仅 C1 使用，不落在镜像里）
#   0x80002000  signature（32 × 32 bit = 128 B）
#   0x80001000  tohost
#   0x8008_0000  「远端 RAM 段」（正例/N2 的 load/store 目标）
#   0x800F_F000  「远端代码页」（取指执行 ecall 桩，镜像里的 .text.far）
#   0x800F_F800  「远端数据页」（正例的 store/load 目标）
#
# signature 语义（64 bit 字，小端在 expected.txt 里拆成两条 32 bit 行）：
#   w0  = 0x0000_0000_00A5_A500  S 态取指成功（全 1 NAPOT 放行了全空间）
#   w1  = 0x1122_3344_5566_7788  远端 RAM 段 store→load 回读
#   w2  = 0xdead_beef_cafe_f00d  远端数据页 store→load 回读
#   w3  = 0x0000_0000_fea5_f00d  远端代码页取指执行（桩写下的标记）
#   w4  = N1 的 mcause（期望 1）        w5  = N1 的 mtval（= s_neg1 的地址）
#   w6  = N2 的远端 load 值（期望 sentinel）
#   w7  = N2 的 store mcause（期望 7）  w8  = N2 的 mtval（= 0x8008_0000）
#   w9  = 0x5a5a_5a5a_5a5a_5a5a  C1 窗口内 store→load 回读
#   w10 = C1 窗口外取指 mcause（期望 1）    w11 = 其 mtval（= 0x80001000）
#   w12 = C1 窗口外 load mcause（期望 5）
#   w13 = C1 窗口外 store mcause（期望 7）
#   w14 = 0x0000_0000_f1f1_f1f1  收尾标记      w15 = 失败时的 mcause（诊断）
#
# 退出协议：tohost = 1 → PASS；tohost = (code<<16)|1 → FAIL。
#
# @spec-ref spec/design/assumptions.md#A-146（全 1 NAPOT = 全空间）
# @spec-ref spec/ip/memory_model.md §4.3（表 6.8 TOR/NAPOT 编码）
# @spec-ref RISC-V Privileged Spec（NAPOT：size = 2^(k+3)，全 1 → 超过实现位宽）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,        0x80002000
    .equ TOHOST,     0x80001000
    .equ FAR_D,      0x80080000
    .equ FAR_CODE,   0x800FF000
    .equ FAR_P,      0x800FF800
    .equ WIN_DATA,   0x80000E00
    .equ OUT_ADDR,   0x80002000
    .equ OUT_FETCH,  0x80001000

    .equ SENTINEL,   0x1122334455667788
    .equ FAR_VAL,    0xDEADBEEFCAFEF00D
    .equ WIN_VAL,    0x5A5A5A5A5A5A5A5A

# =============================================================================
# M 态启动
# =============================================================================
_start:
    li      tp, SIG
    la      t0, h_pos
    csrw    mtvec, t0
    j       phase1

# =============================================================================
# 正例：pmpaddr0 = -1（NAPOT 全 1），cfg = 0x1f（R|W|X|A=NAPOT）
# =============================================================================
    .balign 4
phase1:
    la      t0, h_pos
    csrw    mtvec, t0
    li      t0, -1
    csrw    pmpaddr0, t0
    li      t0, 0x1f
    csrw    pmpcfg0, t0                # entry0 = NAPOT|RWX；entry1..7 = OFF
    la      t0, s_pos
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0                # MPP = S
    mret

# ---- S 态：① 能执行到这里就说明首条取指被放行 ----
    .balign 4
s_pos:
    li      t0, FAR_D
    li      t1, SENTINEL
    sd      t1, 0(t0)                  # ② 远端 RAM 段 store
    ld      a1, 0(t0)
    bne     a1, t1, s_fail
    sd      a1, 8(tp)                  # w1

    li      t0, FAR_P
    li      t1, FAR_VAL
    sd      t1, 0(t0)                  # ③ 远端数据页 store
    ld      a2, 0(t0)
    bne     a2, t1, s_fail
    sd      a2, 16(tp)                 # w2

    li      t1, 0x0000000000A5A500
    sd      t1, 0(tp)                  # w0：全 1 NAPOT 放行了 S 态取指
    li      t0, FAR_CODE
    jr      t0                         # ④ 跳远端代码页取指执行 ecall 桩
    j       s_fail                     # 不会到达

    .balign 4
s_fail:
    li      a0, 0xE1
    j       fail_tohost                # 正例阶段全空间放行，可直接写 tohost

# =============================================================================
# N1：pmpaddr0 = -1，cfg = 0x18（NAPOT 无 R/W/X）→ S 态取指必须 cause 1
# =============================================================================
    .balign 4
phase2:
    la      t0, h_neg1
    csrw    mtvec, t0
    li      t0, -1
    csrw    pmpaddr0, t0
    li      t0, 0x18
    csrw    pmpcfg0, t0
    la      t0, s_neg1
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    mret                               # 取指在 s_neg1 处被 PMP 拒绝

    .balign 4
s_neg1:
    j       s_fail                     # 不可能执行到（取指即故障）

# =============================================================================
# N2：entry0 = 4 KiB 窗口 RWX，entry1 = 全 1 + 只读（0x19）
#     远端 load 成功；远端 store MUST cause 7
# =============================================================================
    .balign 4
phase3:
    la      t0, h_neg2
    csrw    mtvec, t0
    li      t0, 0x20000000             # 4 KiB NAPOT @ 0x8000_0000
    csrw    pmpaddr0, t0
    li      t0, -1                     # 全 1 → 全空间
    csrw    pmpaddr1, t0
    li      t0, 0x000000000000191f     # byte0=0x1f(RWX A=NAPOT) byte1=0x19(R only)
    csrw    pmpcfg0, t0
    la      t0, s_neg2
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    mret

    .balign 4
s_neg2:
    li      t0, FAR_D
    ld      s1, 0(t0)                  # 只读 → 允许
    li      t1, 0x0102030405060708
    sd      t1, 0(t0)                  # 无 W → 必须 cause 7
    ecall                              # 若 store 被错误放行，落到这里（cause 9 → 失败）

# =============================================================================
# C1 对照：pmpaddr0 = 4 KiB NAPOT（**非**全 1），RWX
#     窗口内可访问；窗口外取指/load/store 必须 1/5/7
# =============================================================================
    .balign 4
phase4:
    la      t0, h_ctl_ecall
    csrw    mtvec, t0
    li      t0, 0x20000000
    csrw    pmpaddr0, t0
    li      t0, 0x1f
    csrw    pmpcfg0, t0                # entry1..7 = OFF
    la      t0, s_ctl_inwin
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    mret

    .balign 4
s_ctl_inwin:
    li      t0, WIN_DATA
    li      t1, WIN_VAL
    sd      t1, 0(t0)                  # 窗口内 store（允许）
    ld      s1, 0(t0)                  # 窗口内 load（允许）
    ecall                              # → M（cause 9）

    .balign 4
s_ctl_load:
    li      t0, OUT_ADDR
    ld      a1, 0(t0)                  # 窗口外 load → 必须 cause 5
    ecall                              # 若被放行 → cause 9 → 失败

    .balign 4
s_ctl_store:
    li      t0, OUT_ADDR
    li      t1, 0x0BAD0BAD
    sd      t1, 0(t0)                  # 窗口外 store → 必须 cause 7
    ecall                              # 若被放行 → cause 9 → 失败

# =============================================================================
# 退出
# =============================================================================
    .balign 4
m_done:
    li      t0, SIG
    li      t1, 0x00000000F1F1F1F1
    sd      t1, 112(t0)                # w14
    li      t1, 1
    li      t0, TOHOST
    sd      t1, 0(t0)
1:  j       1b

    .balign 4
fail_m:
    csrr    t5, mcause
    sd      t5, 120(tp)                # w15：诊断用
    li      a0, 0xEE
    j       fail_tohost
fail_tohost:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

# =============================================================================
# M 态陷阱入口（每个阶段用自己的入口，便于直接判定 cause）
# =============================================================================
    .balign 4
h_pos:                                  # 正例：只接受 S 态 ecall（9）
    csrr    t5, mcause
    li      t0, 9
    bne     t5, t0, fail_m
    j       phase2

    .balign 4
h_neg1:                                 # N1：取指访问错误 1，mtval = 出错 PC
    csrr    t5, mcause
    csrr    t4, mtval
    sd      t5, 32(tp)                  # w4
    sd      t4, 40(tp)                  # w5
    li      t0, 1
    bne     t5, t0, fail_m
    la      t1, s_neg1
    bne     t4, t1, fail_m
    j       phase3

    .balign 4
h_neg2:                                 # N2：store 访问错误 7
    csrr    t5, mcause
    csrr    t4, mtval
    sd      s1, 48(tp)                  # w6：远端 load 的回读值
    sd      t5, 56(tp)                  # w7
    sd      t4, 64(tp)                  # w8
    li      t0, 7
    bne     t5, t0, fail_m
    li      t0, FAR_D
    bne     t4, t0, fail_m
    li      t0, SENTINEL
    bne     s1, t0, fail_m
    j       phase4

    .balign 4
h_ctl_ecall:                            # C1：窗口内访问成功（ecall 9）
    csrr    t5, mcause
    li      t0, 9
    bne     t5, t0, fail_m
    sd      s1, 72(tp)                  # w9
    li      t0, WIN_VAL
    bne     s1, t0, fail_m
    la      t0, h_ctl_fetch
    csrw    mtvec, t0
    li      t0, OUT_FETCH
    csrw    mepc, t0                    # 窗口外取指
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    mret

    .balign 4
h_ctl_fetch:                            # C1：窗口外取指 → cause 1
    csrr    t5, mcause
    csrr    t4, mtval
    sd      t5, 80(tp)                  # w10
    sd      t4, 88(tp)                  # w11
    li      t0, 1
    bne     t5, t0, fail_m
    li      t0, OUT_FETCH
    bne     t4, t0, fail_m
    la      t0, h_ctl_load
    csrw    mtvec, t0
    la      t0, s_ctl_load
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    mret

    .balign 4
h_ctl_load:                             # C1：窗口外 load → cause 5
    csrr    t5, mcause
    sd      t5, 96(tp)                  # w12
    li      t0, 5
    bne     t5, t0, fail_m
    la      t0, h_ctl_store
    csrw    mtvec, t0
    la      t0, s_ctl_store
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    mret

    .balign 4
h_ctl_store:                            # C1：窗口外 store → cause 7
    csrr    t5, mcause
    sd      t5, 104(tp)                 # w13
    li      t0, 7
    bne     t5, t0, fail_m
    j       m_done

# =============================================================================
# 远端代码页：在 0x800F_F000 上执行一条 S 态 ecall（证明全 1 NAPOT 放行该处取指）
# =============================================================================
    .section .text.far, "ax"
    .balign 4
    .globl far_stub
far_stub:
    li      a0, 0xFEA5F00D
    sd      a0, 24(tp)                  # w3
    ecall                               # → M（cause 9）

    .section .text
