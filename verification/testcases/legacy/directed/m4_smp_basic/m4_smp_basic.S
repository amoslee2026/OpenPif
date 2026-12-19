#=============================================================================
# m4_smp_basic.S —— OPENPIF M4-C1 多 hart 基本用例（4 hart × CLINT MSIP 唤醒）
#
# 拓扑（唯一设计输入：qb920_cluster 的 C1 形态，见 spec/design/mas_cluster.md）:
#   4 个 hart 跑**同一份镜像**，靠 `mhartid` 分流：
#     hart0 = 主核：写自己的槽位 → 清 done → 用 CLINT.MSIP1..3 唤醒其余 3 核
#                    → 轮询 3 个 done 标志 → 校验 4 个槽位 → tohost=1
#     hart1..3    = 从核：自旋等 M 态软中断；在 trap handler 里清自己的 MSIP、
#                    写自己的槽位、置 done，然后自旋不返回
#
# 判据（全部由本程序自检 + signature 对照固定）:
#   1. 每核读到 mhartid ∈ {0,1,2,3}（越界直接 tohost 失败码）；
#   2. 槽位 i 的值 = 0xA5000000 + i，且槽位 i 由 hart i 写（槽位地址由 mhartid
#      算）。若 4 核都读成 0，只有槽位 0 被写，其余槽位保持 0 → 自检失败；
#   3. 每核都真的被 MSIP 唤醒（done[i] 由 handler 置位，handler 只在收到
#      M 态软中断时执行）；
#   4. 无跨核数据竞争：每个 hart 只写**自己的**槽位与 done 标志，主核只读。
#   → 校验通过后 hart0 在 signature 区 0x8000_1040 写 0x0000000F，再 tohost=1。
#
# 存储器映射（与 verification/tb/vcs/tb_openpif_cluster.sv、verification/tb/harness/openpif_cluster_main.cpp 一致）:
#   0x8000_0000  程序/数据 RAM（1 MiB）
#   0x80002000  signature 区（32 × 32 bit = 128 B）
#                  +0x000..0x01F：4 个槽位（每个 8 B，槽位 i @ +8i）
#                  +0x040       ：主核自检结果（0xF = 全通过）
#   0x8000_1100  done 标志（每个 8 B，done[i] @ +8i）—— **NC 窗口内**
#   0x80001000  tohost（写 1 = PASS）
#   0x4004_0000  CLINT：MSIP[h] @ +4h
#
# 为什么共享数据 MUST 放在 NC 窗口（0x80002000..0x8000_2FFF）:
#   C1 **不做** L1 一致性（spec/ip/scope.md「M4-C1」）。各核的 L1D/L2 私有，
#   cacheable 页上的跨核写不会自动可见。`openpif_pma_nc()` 把 0x80002000..0x2FFF
#   判成「可访问 + 强制旁路 cache」，所以这里的写直达存储器、读总是取最新值 ——
#   这正是「non-shareable 页由软件维护」的最小可行做法（R3S1 p91）。
#
# 编译 / 生成 hex：
#   cd verification/testcases/directed/m4_smp_basic && ./build.sh            # 只重生成 hex
#   ./build.sh --golden                                          # 跑一次 RTL 固化 expected.txt
#
# @spec-ref: plan/m4_plan.md §5.4（C1 判据）
# @spec-ref: spec/design/mas_cluster.md §4/§5（仲裁、PIC 窗口、多 hart TB 契约）
# @spec-ref: R3S1 PDF p113（CLINT 按核线性）、p365（mhartid）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,   0x80002000
    .equ DONE_BASE,  0x80001100
# @spec-why GO 闸（竞态修复，2026-11-15）：worker 的 trap handler 原先一进来就清自己的
#   MSIP，而主核在 `sw MSIP[i]=1` 后**立刻回读**该寄存器写进 signature（SIG+0x50/0x58/0x60）。
#   两者没有握手 ⇒ 回读值取决于 worker 响应快慢（取指更快时会读到 0）。
#   GO[i] 把「清 MSIP」推迟到主核回读**之后**，使回读值确定性地为 1；
#   被校验的语义（写 MSIP 能读回 1）保持原样，未弱化。
.equ GO_BASE,    0x80001120
    .equ TOHOST,     0x80001000
    .equ CLINT_BASE, 0x40040000

_start:
    csrr    s0, mhartid             # s0 = 本 hart 的 id
    li      t0, 4
    bltu    s0, t0, 1f
    # mhartid 越界（配置错误）：直接失败
    li      t0, 0xDEAD0000
    or      t0, t0, s0
    li      t1, TOHOST
    sd      t0, 0(t1)
2:  j       2b

1:
    la      t0, trap_handler        # mtvec 直连模式
    csrw    mtvec, t0
    li      t0, 8                   # mie.MSIE = bit3
    csrs    mie, t0
    li      t0, 8                   # mstatus.MIE = bit3
    csrs    mstatus, t0

    bnez    s0, worker_spin         # 非主核：等软中断唤醒

# ---------------------------------------------------------------------------
# hart0：主核
# ---------------------------------------------------------------------------
master:
    li      t1, SIG_BASE
    slli    t2, s0, 3
    add     t2, t1, t2              # slot[s0]
    li      t3, 0xA5000000
    or      t3, t3, s0
    sd      t3, 0(t2)               # 写自己的槽位（值与索引互相印证）

    li      t4, DONE_BASE           # 清 4 个 done 标志
    sd      zero,  0(t4)
    sd      zero,  8(t4)
    sd      zero, 16(t4)
    sd      zero, 24(t4)

    # @spec-why 回读顺序与竞态（2026-11-16）：worker 的 trap_handler 一进来就清自己的
    #   MSIP，而本节「写 MSIP → 立刻回读」之间**没有握手** ⇒ 回读值取决谁先到
    #   （块缓冲让 worker 更快 ⇒ 回读变 0，word[24] 期望 1 得 0）。
    #   修法保持原意（验证 CLINT 寄存器写后读回 == 1）：先把 3 个 MSIP 全写 1 并**回读记录**，
    #   之后才 `wfi`/自旋等待——worker 的清零发生在被唤醒之后，不会抢在回读之前。
    li      t5, CLINT_BASE          # 唤醒 hart1..3（MSIP[h] @ +4h）
    li      t6, 1
    sw      t6,  4(t5)
    sw      t6,  8(t5)
    sw      t6, 12(t5)

    # 回读 MSIP1..3（PIC 窗口译码 + APB 写/读自检；0x4004_0000 起的字）
    lw      a4,  4(t5)              # MSIP 是 32 位寄存器 ⇒ MUST 用 lw
    lw      a5,  8(t5)              #   （旧版用 8 字节 ld 落在 device 段且非对齐，
    lw      a6, 12(t5)              #    依赖 ex_mem_split 拆分设备访问的缺陷；见 README）
    li      t1, SIG_BASE
    sd      a4, 0x50(t1)
    sd      a5, 0x58(t1)
    sd      a6, 0x60(t1)

    # 回读完成 ⇒ 放 worker 过闸（此后它们才会清自己的 MSIP）
    li      t4, GO_BASE
    li      t5, 1
    sd      t5,  8(t4)
    sd      t5, 16(t4)
    sd      t5, 24(t4)

wait_all:
    ld      a0,  8(t4)              # done[1]
    ld      a1, 16(t4)              # done[2]
    ld      a2, 24(t4)              # done[3]
    and     a3, a0, a1
    and     a3, a3, a2
    beqz    a3, wait_all

    # ---- 校验槽位：slot[i] == 0xA5000000 + i ----
    li      t1, SIG_BASE
    ld      a0,  0(t1)
    ld      a1,  8(t1)
    ld      a2, 16(t1)
    ld      a3, 24(t1)

    li      a4, 0xA5000000
    bne     a0, a4, fail_slot0
    addi    a4, a4, 1
    bne     a1, a4, fail_slot1
    addi    a4, a4, 1
    bne     a2, a4, fail_slot2
    addi    a4, a4, 1
    bne     a3, a4, fail_slot3

    li      a4, 0xF
    sd      a4, 0x40(t1)            # 自检结果（signature 可对照）
    j       pass

fail_slot0:
    li      a5, 0xA5010000
    j       fail_tohost
fail_slot1:
    li      a5, 0xA5020000
    j       fail_tohost
fail_slot2:
    li      a5, 0xA5030000
    j       fail_tohost
fail_slot3:
    li      a5, 0xA5040000
    j       fail_tohost

fail_tohost:
    li      t0, TOHOST
    sd      a5, 0(t0)
3:  j       3b

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
4:  j       4b

# ---------------------------------------------------------------------------
# hart1..3：等 M 态软中断
#   **自旋体不能是单指令跳转**：core 的中断只在「EX 提交一条**非**跳转指令」
#   的边界采样（openpif_core.sv 文件头 caution 7：「分支/跳转/xret 提交拍不取
#   中断」）。`1: j 1b` 这种 1 指令循环会让 EX 每拍都是跳转 → 中断永不响应。
#   这里放 4 条非跳转指令 + 1 条 `j`，保证每轮都有可采样的边界。
# ---------------------------------------------------------------------------
worker_spin:
    addi    t0, t0, 1
    addi    t1, t1, 1
    addi    t2, t2, 1
    addi    t3, t3, 1
5:  j       worker_spin

# ---------------------------------------------------------------------------
# trap handler：只接受 M 态软中断（cause = 0x8000_0000_0003）
#   处理：清自己的 MSIP → 写自己的槽位 → 置 done → 不再返回（自旋等待结束）
# ---------------------------------------------------------------------------
trap_handler:
    csrr    t0, mcause
    li      t1, 3
    li      t2, 0x8000000000000000
    or      t1, t1, t2
    bne     t0, t1, unexpected

    csrr    s0, mhartid             # 用 mhartid 定自己的地址（不依赖 mscratch）
    li      t3, CLINT_BASE
    slli    t4, s0, 2
    add     t3, t3, t4
    # 注意：这里**不**立刻清 MSIP（见 GO_BASE 的 @spec-why），等主核回读后再清

    li      t5, SIG_BASE
    slli    t4, s0, 3
    add     t5, t5, t4
    li      t6, 0xA5000000
    or      t6, t6, s0
    sd      t6, 0(t5)               # 写自己的槽位

    li      t5, DONE_BASE
    add     t5, t5, t4
    li      t6, 1
    sd      t6, 0(t5)               # 先槽位后 done（NC 强序，主核可见）

    # ---- GO 闸：等主核回读完 MSIP 再清自己的 MSIP ----
    #   循环体含非跳转指令（`ld`），保证中断采样边界语义不受影响。
    li      t5, GO_BASE
    add     t5, t5, t4
wait_go:
    ld      t6, 0(t5)
    beqz    t6, wait_go
    sw      zero, 0(t3)             # 此时主核已回读 ⇒ 协作式清 MSIP

done_spin:
6:  j       6b

unexpected:
    li      t0, TOHOST
    li      t1, 0xDEAD0001
    or      t1, t1, s0
    sd      t1, 0(t0)
7:  j       7b
