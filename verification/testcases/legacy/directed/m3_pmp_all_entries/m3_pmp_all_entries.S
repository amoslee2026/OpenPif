# =============================================================================
# m3_pmp_all_entries.S —— PMP 全部 16 条表项的「可写性 + 高编号表项真的被译码」
#
# 为什么需要这个用例（FCOV F2，见 plan/ongoing/fcov_plan.md §5.2）：
#   现有 PMP 用例（m3_pmp_napot_full / m3_mmu_cov / m3_fault_cov）只用到
#   pmpaddr0..#5。默认配置 `PMP_ENTRIES = 16`（openpif_params_pkg.sv:307，W0），
#   `pmpaddr6..#15` 从来没有被**任何**用例访问过 —— 功能覆盖的
#   `cg_csr::cp_addr.pmpaddr_3b6..3bf`（10 个 bin）因此全空。
#   只写 CSR 不算覆盖：本用例还要证明「第 14/15 条表项真的参与地址判定」，
#   否则 WARL 把高位表项吞掉也能让 CSR 读回自洽。
#
# 判据（期望值见 expected.txt，由仓内 ISS 生成，逐字比对）：
#   A 段（可写性）
#     A1 pmpcfg0 / pmpcfg2 全写 0 后读回必须全 0（w1）。
#        ⚠ RV64 只有**偶数号** pmpcfg：pmpcfg0（0x3A0）= entry0~7、
#        pmpcfg2（0x3A2）= entry8~15；pmpcfg1/pmpcfg3（0x3A1/0x3A3）在 RV64
#        下**不存在**，访问即非法指令（cause 2）。依据 R3S1 图 6.5 / 表 4.3
#        （spec/ip/memory_model.md §4.2）、RTL `openpif_csr.f_is_pmpcfg`（仅偶地址）。
#     A2 pmpaddr_i 写 `0x2000_0000 + 0x400*i`（i=0..15），逐条读回；
#        16 条读回值与期望的 OR-累积必须为 0（w0）；任何一条被吞/WARL 截断 → 非 0。
#        ⚠ 期望值必须满足「G=10 粒度」：本核 4 KB 粒度（priv §3.7.1，
#        rtl/csr/openpif_pmp.sv 头注「粒度 G=10：OFF/TOR 的低 G 位读为全 0，
#        NAPOT 的低 G-1 位读为全 1」，I-222）。A2 阶段 pmpcfg=0 ⇒ 全部 OFF
#        ⇒ 低 10 位读 0。因此图样按 1024 B 对齐（步长 0x400），写值与读回值恒等；
#        2026-11-26 更正：旧版写 `0x2000_0000 + i`（低 10 位非 0）却在读回时
#        期望**原值**，与 RTL 的粒度规范化冲突（实测 tohost=0x10001 = ERR_A_READBACK）。
#   B 段（高编号表项的功能性）
#     B1 entry14 = NAPOT @ 0x8000_0000，RWX（0x1f）→ S 态**取指**必须成功。
#        （pmpaddr14 = 0x2000_07FF：尾 1 个数 11 ⇒ 16 KiB，覆盖代码页 + tohost 页
#         + signature 页。2026-11-26 更正：原 8 KiB（0x2000_03FF）只能覆盖
#         0x8000_0000..0x8000_1FFF；retarget 后 signature 落在 0x8000_2000，S 态写
#         signature 会被 entry15（只读）拒绝 ⇒ 用例在 B2 之前就 trap，靠
#         「cause 7 + mtval=0」的旧口径**假绿**（I-249 修正 tval 后暴露）。）
#     B2 entry15 = NAPOT @ 0x8000_0000，只读（0x19）：
#        （pmpaddr15 = 0x2003_FFFF：尾 1 个数 18 ⇒ 2 MiB，含远页；entry14 编号更小，
#         16 KiB 窗口仍由 entry14 的 RWX 生效）
#        S 态 load 该页 必须成功且读回 M 态写下的哨兵（w2）；
#        S 态 store 该页 必须 cause 7、mtval = **故障 VA**（= FAR_PAGE）。依据
#        R3S1 表 5.2（修订 06：cause 5/7 的 tval 由「置 0」改为「访问 VA」）与
#        spec/ip/exceptions.md §2.6（按 R2S1 置 0 视为不符合本基线 ⇒ MUST 填 VA）。
#        as-built 曾恒置 0（rtl/lsu/openpif_lsu.sv:1443-1448），I-249 已按 spec 修正；
#        本用例此前为贴合 as-built 断言 0，现改回期望故障 VA（判据变更见 I-249）。
#        ⇒ 若 entry15 被硬件忽略，A2 仍可能通过，但 B2 会被放行（store 不 trap，
#          用例走 ERR_STORE_NO_TRAP 失败）。
#   C 段（读回快照，便于事后判读）
#     w5 = pmpaddr15 读回值（期望 0x2003_ffff）
#     w6 = pmpcfg2 读回值（期望 0x191f_0000_0000_0000：entry14=0x1f 在 byte6、entry15=0x19 在 byte7）
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、verification/tb/vcs/tb_openpif_core.sv 一致）：
#   0x8000_0000  代码（.text MUST < 0xE00，link.ld 有 ASSERT）
#   0x80002000  signature（16 × 64 bit = 128 B，本用例用 w0..w6）
#   0x80001000  tohost
#   0x800F_F000  「远页」（entry15 的目标；M 态先写哨兵，S 态只读放行、写被拒）
#
# signature 语义（64 bit 字；expected.txt 里按小端拆成两条 32 bit 行）：
#   w0 = A 段 pmpaddr 读回 OR 累积（0 = 16 条全部与期望一致）
#   w1 = A 段 pmpcfg0/pmpcfg2 读回 OR 累积（0 = 全 0）
#   w2 = B2 的 S 态 load 值（期望 SENTINEL）
#   w3 = B2 的 store mcause（期望 7）
#   w4 = B2 的 store mtval（期望 FAR_PAGE：R3S1 表 5.2 修订 06 / spec §2.6）
#   w5 = pmpaddr15 读回（期望 0x2003_ffff）
#   w6 = pmpcfg2 读回（期望 0x191f_0000_0000_0000）
#   w7 = 收尾标记 0x0000_0000_f2f2_f2f2
#   w15 = 失败时的 mcause（诊断）
#
# 退出协议：tohost = 1 → PASS；tohost = (code<<16)|1 → FAIL（code 见 ERR_*）。
#
# @spec-ref RISC-V Privileged Spec v1.10 §3.6（PMP：pmpcfg/pmpaddr 编码与 A 字段）
# @spec-ref 手册 §6.4（PMP/ePMP）；spec/ip/memory_model.md §4.3（表 6.8）
# @spec-ref plan/ongoing/fcov_plan.md §5.2 F2（本用例的覆盖目标）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,        0x80002000
    .equ TOHOST,     0x80001000
    .equ FAR_PAGE,   0x800FF000

    .equ PAT_BASE,   0x20000000          # pmpaddr 基准值（每组不同，便于逐条判读）
    .equ PA14,       0x200007FF          # NAPOT 16 KiB @ 0x8000_0000（尾 1 = 11）
    .equ PA15,       0x2003FFFF          # NAPOT 2 MiB @ 0x8000_0000（尾 1 = 18）
    # pmpcfg2 是 **64 bit** 寄存器：entry8..15 依次占 byte0..byte7。
    # entry14（byte6）= 0x1f（R|W|X|NAPOT），entry15（byte7）= 0x19（R|NAPOT）
    .equ CFG2_EXP,   0x191F000000000000

    .equ SENTINEL,   0x5A5A5A5A5A5A5A5A

    # ---- 失败码 ----
    .equ ERR_A_READBACK,   1             # pmpaddr 读回与期望不符
    .equ ERR_A_CFG,        2             # pmpcfg0/pmpcfg2 写 0 后读回非 0
    .equ ERR_C_CFG2,       3             # pmpcfg2 读回不符
    .equ ERR_C_ADDR15,     4             # pmpaddr15 读回不符
    .equ ERR_FETCH,        5             # S 态取指被拒（entry14 未被译码）
    .equ ERR_LOAD,         6             # S 态 load 被拒/值不符（entry15 未被译码）
    .equ ERR_STORE_NO_TRAP,7             # S 态 store 未被拒（entry15 只读位未生效）
    .equ ERR_STORE_CAUSE,  8             # store 的 mcause/mtval 不符
    .equ ERR_TRAP,         9             # 未预期异常

# =============================================================================
# M 态启动
# =============================================================================
_start:
    li      tp, SIG
    la      t0, h_exc
    csrw    mtvec, t0

# ---- A1：pmpcfg0 / pmpcfg2 全写 0（RV64 只有偶数号 pmpcfg；0x3A1/0x3A3 不存在）-------
    csrw    pmpcfg0, zero
    csrw    pmpcfg2, zero

# ---- A2：pmpaddr0..15 逐条写不同值（覆盖 0x3B0..0x3BF 全部地址）--------------
    li      t1, PAT_BASE
    csrw    pmpaddr0,  t1
    addi    t1, t1, 0x400
    csrw    pmpaddr1,  t1
    addi    t1, t1, 0x400
    csrw    pmpaddr2,  t1
    addi    t1, t1, 0x400
    csrw    pmpaddr3,  t1
    addi    t1, t1, 0x400
    csrw    pmpaddr4,  t1
    addi    t1, t1, 0x400
    csrw    pmpaddr5,  t1
    addi    t1, t1, 0x400
    csrw    pmpaddr6,  t1
    addi    t1, t1, 0x400
    csrw    pmpaddr7,  t1
    addi    t1, t1, 0x400
    csrw    pmpaddr8,  t1
    addi    t1, t1, 0x400
    csrw    pmpaddr9,  t1
    addi    t1, t1, 0x400
    csrw    pmpaddr10, t1
    addi    t1, t1, 0x400
    csrw    pmpaddr11, t1
    addi    t1, t1, 0x400
    csrw    pmpaddr12, t1
    addi    t1, t1, 0x400
    csrw    pmpaddr13, t1
    addi    t1, t1, 0x400
    csrw    pmpaddr14, t1
    addi    t1, t1, 0x400
    csrw    pmpaddr15, t1

# ---- A2b：逐条读回，与期望 OR-累积（t2 = 累积，t3 = 单条差异）----------------
    li      t2, 0
    li      t1, PAT_BASE
    csrr    t3, pmpaddr0
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr1
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr2
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr3
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr4
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr5
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr6
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr7
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr8
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr9
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr10
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr11
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr12
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr13
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr14
    xor     t3, t3, t1
    or      t2, t2, t3
    addi    t1, t1, 0x400
    csrr    t3, pmpaddr15
    xor     t3, t3, t1
    or      t2, t2, t3

    sd      t2, 0(tp)                   # w0 = pmpaddr 读回差异累积
    bnez    t2, fail_readback

# ---- A1b：pmpcfg0 / pmpcfg2 读回必须全 0 -------------------------------------
    csrr    t3, pmpcfg0
    csrr    t4, pmpcfg2
    or      t3, t3, t4
    sd      t3, 8(tp)                   # w1
    bnez    t3, fail_cfg

# =============================================================================
# B 段：entry14 放行代码页（RWX），entry15 只读放行远页
# =============================================================================
    li      t0, PA14
    csrw    pmpaddr14, t0
    li      t0, PA15
    csrw    pmpaddr15, t0
    li      t0, CFG2_EXP
    csrw    pmpcfg2, t0                 # entry14=0x1f(NAPOT RWX)、entry15=0x19(NAPOT R)

# ---- C：读回快照 -------------------------------------------------------------
    csrr    t3, pmpaddr15
    sd      t3, 40(tp)                  # w5
    li      t0, PA15
    bne     t3, t0, fail_addr15
    csrr    t3, pmpcfg2
    sd      t3, 48(tp)                  # w6
    li      t0, CFG2_EXP
    bne     t3, t0, fail_cfg2

# ---- B0：M 态写哨兵到远页（M 态在 L=0 时绕过 PMP）---------------------------
    li      t0, FAR_PAGE
    li      t1, SENTINEL
    sd      t1, 0(t0)

# ---- 进 S 态（mepc = s_check；MPP = S）--------------------------------------
    la      t0, s_check
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0                 # 清 MPP
    li      t0, 0x800
    csrs    mstatus, t0                 # MPP = S
    mret

# =============================================================================
# S 态：取指成功 ⇒ entry14 生效；load 远页成功 ⇒ entry15 的 R 位生效；
#       store 远页必须 trap（cause 7）
# =============================================================================
    .balign 4
s_check:
    li      t0, FAR_PAGE
    ld      a1, 0(t0)                   # B2：只读 → 必须成功
    sd      a1, 16(tp)                  # w2
    li      t1, SENTINEL
    bne     a1, t1, s_fail

    li      t1, 0x0BAD0BAD
    sd      t1, 0(t0)                   # B2 负例：无 W → 必须 cause 7
    li      a0, ERR_STORE_NO_TRAP       # 若被放行，走到这里 → 失败
    j       fail_tohost

    .balign 4
s_fail:
    li      a0, ERR_LOAD
    j       fail_tohost

# =============================================================================
# 退出
# =============================================================================
    .balign 4
m_done:
    li      t0, SIG
    li      t1, 0x00000000F2F2F2F2
    sd      t1, 56(tp)                  # w7
    li      t1, 1
    li      t0, TOHOST
    sd      t1, 0(t0)
1:  j       1b

    .balign 4
fail_m:
    csrr    t5, mcause
    sd      t5, 120(tp)                 # w15：诊断
    li      a0, ERR_TRAP
    j       fail_tohost
fail_readback:
    li      a0, ERR_A_READBACK
    j       fail_tohost
fail_cfg:
    li      a0, ERR_A_CFG
    j       fail_tohost
fail_addr15:
    li      a0, ERR_C_ADDR15
    j       fail_tohost
fail_cfg2:
    li      a0, ERR_C_CFG2
    j       fail_tohost
fail_tohost:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

# =============================================================================
# M 态陷阱入口
#   h_exc   ：S 态 store 远页 → cause 7 + mtval = FAR_PAGE（R3S1 表 5.2 修订 06）
#   h_sfault：S 态取指被拒 → cause 1（entry14 没生效的失败路径）
# =============================================================================
    .balign 4
h_exc:
    csrr    t5, mcause
    csrr    t4, mtval
    sd      t5, 24(tp)                  # w3
    sd      t4, 32(tp)                  # w4
    li      t0, 7
    bne     t5, t0, h_unexpected
    # mtval 口径：`R3S1` 表 5.2（修订 06：cause 5/7 的 tval = 访问 VA）与
    # `spec/ip/exceptions.md §2.6`（按 R2S1 置 0 视为不符合本基线）⇒ MUST 填 VA。
    # as-built 曾恒取 0（I-249 已按 spec 修正）；本用例此前为贴合 as-built 断言 0。
    li      t0, FAR_PAGE
    bne     t4, t0, h_unexpected
    j       m_done

    .balign 4
h_unexpected:
    sd      t5, 120(tp)
    li      a0, ERR_STORE_CAUSE
    j       fail_tohost
