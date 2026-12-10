#=============================================================================
# m4_mhartid.S —— mhartid（0xF14）语义定向用例（单 hart top：openpif_core）
#
# 目的（R3S1 PDF p365）:
#   「非机器模式访问和机器模式写操作访问都会导致非法指令异常」⇒
#     1. M 态读 mhartid 合法，值 = `i_hart_id`（本 TB 接 0）；
#     2. M 态**写** mhartid → 非法指令（cause 2），mtval = 该指令编码；
#     3. S 态读 mhartid → 非法指令（cause 2），且 trap 时 mstatus.MPP = 01（S）；
#     4. 上述非法访问不破坏 CSR 状态（再次读仍为 0）。
#
# 为什么单核 top 上跑: 本用例验证的是 CSR 语义（不是多 hart 拓扑），
# 在 `openpif_core` 上跑可以同时守住 38 例既有路径（R11：mhartid 从「读 0 不抛
# 异常」改成「写/非 M 访问抛异常」后，任何旧用例踩到都会被这条用例暴露）。
#
# golden: 由本仓 Go ISS 生成（`models/iss/cmd/openpifiss`，单核模型即可；ISS 的
#   `CheckCSRPriv` 与 RTL 的 `csr_mhartid_gate` 同口径）。
#
# 内存映射（与 harness/TB 一致）:
#   0x8000_0000 程序/数据；0x80002000 signature（6 × 64 bit）；0x80001000 tohost
#
# 编译 / 生成 hex 与 golden：
#   cd verification/testcases/directed/m4_mhartid && ./build.sh
#
# @spec-ref: spec/ip/csr.md（CSR 地址与权限）
# @spec-ref: R3S1 PDF p365（mhartid 只读 + M-only）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

_start:
    la      t0, trap_handler
    csrw    mtvec, t0               # 直连模式
    li      tp, SIG_BASE

    # ---------- 1) M 态读 mhartid ----------
    csrr    a0, mhartid             # 期望 0（i_hart_id 接 0）

    # ---------- 2) M 态写 mhartid → 非法指令 ----------
    la      s10, 1f                 # trap 后回到这里（由 handler 设 mepc）
    li      t1, 0x1234
    csrw    mhartid, t1             # 期望 cause 2
1:
    mv      a1, t5                  # mcause
    mv      a2, t4                  # mtval（指令编码）

    # ---------- 3) 进 S 态读 mhartid → 非法指令 ----------
    # 先给 S 态一条覆盖全空间的 PMP TOR 表项（无匹配表项时 S/U 态任何访问都
    # 被拒 → 连取指都会 fault，这与本用例要测的 CSR 权限无关，先排除）。
    li      t0, 0x3FFFFFFFFF        # pmpaddr[PA39:2] 全 1 → TOR 顶 0x1_0000_0000
    csrw    pmpaddr0, t0
    li      t0, 0x0F                # e0 = TOR | RWX
    csrw    pmpcfg0, t0

    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800              # MPP = 00
    csrc    mstatus, t0
    li      t0, 0x0800              # MPP = 01（S）
    csrs    mstatus, t0
    li      t0, 0x0080              # MPIE = 1
    csrs    mstatus, t0
    mret

s_entry:
    la      s10, 2f                 # handler 会把 MPP 置回 M 再 mret
    li      t5, 0x0BAD              # 哨兵：若没触发 trap，t5 保持 0xBAD
    csrr    a3, mhartid             # 期望 cause 2（非 M 态访问）→ a3 不被改写
2:
    mv      a7, t5                  # 实际 mcause（2 = 非法指令；0xBAD = 没 trap）
    # MPP MUST 取 handler 入口采样到的 t3：`mret` 按规范把 MPP 置成「最低支持特权级」
    # （U），事后再读 mstatus 已经看不到 trap 时的那两位。
    srli    a4, t3, 11
    andi    a4, a4, 3               # 期望 1（trap 发生在 S 态）

    # ---------- 4) 状态未被破坏：再读一次 ----------
    csrr    a5, mhartid             # 期望仍为 0

    # ---------- 写 signature ----------
    sd      a0,   0(tp)             # M 态 mhartid 读值（0）
    sd      a1,   8(tp)             # csrw mhartid 的 mcause（2）
    sd      a2,  16(tp)             # 该指令的 mtval（指令编码）
    sd      a3,  24(tp)             # S 态 csrr 的目的寄存器（应保持 0）
    sd      a7,  32(tp)             # S 态访问的 mcause（2；0xBAD = 没 trap）
    sd      a4,  40(tp)             # 该 trap 时的 MPP（1 = S）
    sd      a5,  48(tp)             # 再次 M 态读 mhartid（0）

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
3:  j       3b

# ---------------------------------------------------------------------------
# trap handler：记录现场 → mepc = s10（主流程预设）→ MPP=M → mret
#   结果经 t3（trap 时 mstatus）/ t4（mtval）/ t5（mcause）/ t6（trap 时 pc）返回。
#   M 态 handler 不保存 GPR（定向用例约定，同 m1_csr_trap.S）。
# ---------------------------------------------------------------------------
trap_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    csrr    t4, mtval
    csrr    t3, mstatus
    csrw    mepc, s10
    li      t0, 0x1800
    csrc    mstatus, t0             # MPP = 00
    csrs    mstatus, t0             # MPP = 11（M）
    mret
