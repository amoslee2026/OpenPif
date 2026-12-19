#=============================================================================
# m4_coh_dvm.S —— M4-C2-2 litmus：跨核 `sfence.vma` 广播（DVM TLB-ALL）
#
# 被测对象（`plan/m4_plan.md` §5.5.2 的 DVM 行 / R3S1 p135）:
#   hart0 执行 `sfence.vma` → core 的 DVM 发送侧（op=0 = TLB-ALL）→
#   `openpif_coh_l2` 广播给**其余所有 hart** → 各 hart 的 `dvm_rx` 驱动 MMU flush
#   → 回 ack → 发起核的 `i_core_dvm_done` 才放行 EX。
#   因此「另一核的 sfence」必须让本核的 DTLB 项失效。
#
# 判据（三阶段，全部用 NC 握手变量定序）:
#   P1  hart1 在 S 态翻译下一次 `ld VA_X` → PA_A（值 0xAAAA0001），**填本核 DTLB**
#   P2  hart0 把 L0[0] 改成指向 PA_C（值 0xCCCC0003），**不发 sfence**；
#       hart1 再读 VA_X → 命中旧 DTLB 项，仍读 0xAAAA0001（观测值，见下）
#   P3  hart0 把 L0[0] 改成指向 PA_D（值 0xDDDD0004），随后 `sfence.vma`；
#       hart1 再读 VA_X → **必须** 0xDDDD0004（重走查 ⇒ 本核旧 TLB 项已被
#       远端 sfence 广播失效）
#   P4  hart1 执行代码桩 0x8000_9000（旧指令 `addi a0,0,1; ret`）→ a0 = 1（填 L1I）
#   P5  hart0 把桩改成 `addi a0,0,2; ret` 后 `fence.i`（DVM op=2 = PICI 广播）；
#       hart1 再执行同一桩 → **必须** a0 = 2（L1I 已失效 ⇒ 重新取指）
#   PASS 条件：P1 == 0xAAAA0001 且 P3 == 0xDDDD0004 且 P4 == 1 且 P5 == 2
#              且 hart1 自检字 == 0xF（四位分别对应 P1/P3/P4/P5）。
#
#   P2 只进 signature 作证据，**不进 PASS 条件**：RISC-V 规定「改 PTE 后未
#   sfence」的行为是 UNSPECIFIED，断言「必须读到旧值」会把未定义行为写进判据；
#   但本仓 as-built 的 DTLB 是缓存式 TLB，P2 的旧值正是「P3 的重走查只能来自
#   远端失效」这一因果链的直接旁证。
#
# 为什么 hart1 **自己一次 sfence.vma 都不发**:
#   本核若发 sfence.vma，本地 flush 与 DVM 广播都会发生，就无法归因到跨核通路。
#   hart1 全程只 `csrw satp`（复位后 TLB 为空）+ 三次 `ld VA_X`。
#
# 存储器映射（RAM 1 MiB @ 0x8000_0000；NC 窗口 = 0x80002000..0x8000_2FFF）:
#   0x80002000  signature（32 × 32 bit，NC）
#   0x8000_1100  握手变量 SYN（NC；软件维护，不参与硬件一致性）
#   0x80001000  tohost（NC）
#   0x8000_3000  根页表 ROOT（cacheable + shareable）
#   0x8000_4000  一级页表 L1
#   0x8000_5000  零级页表 L0（hart0 在此改 PTE）
#   0x8000_6000  PA_A（0xAAAA0001）/ 0x8000_7000 PA_C / 0x8000_8000 PA_D
#   VA_X = 0x4000_0000：root[1] → L1[0] → L0[0] → 4 KiB 叶
#
# 一致性前提：4 个 hart 都置 `MSMPR.SMPEN = 1`（R3S1 p157）。PTE 与数据页落在
# `openpif_pma_sh()` 窗口内（A-154）⇒ hart0 的 PTE 写会让 hart1 的 L1D 副本失效，
# hart1 的重走查才一定从 L2 拿到新 PTE。DVM 广播本身与 SMPEN 无关
# （`openpif_coh_l2` 的 K_DVM 目标掩码 = `~src_init`，只受 `*_BROAD_DIS` 影响）。
#
# @spec-ref: plan/m4_plan.md §5.5.2（DVM：核 → 序列器 → 各核 → ack）
# @spec-ref: spec/design/mas_cluster.md §7（cluster DVM 接口）
# @spec-ref: R3S1 PDF p135（DVM message type：TLB Invalidate）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,  0x80002000
    .equ SYN,       0x80001100
    .equ TOHOST,    0x80001000
    .equ ROOT_PT,   0x80003000
    .equ L1_PT,     0x80004000
    .equ L0_PT,     0x80005000
    .equ PA_A,      0x80006000
    .equ PA_C,      0x80007000
    .equ PA_D,      0x80008000
    .equ VA_X,      0x40000000
    .equ STUB,      0x80009000              # 代码桩（cacheable；运行期由 hart0 改写）
    .equ MSMPR,     0x7f3

    # SYN 偏移（NC 握手）
    .equ S_GO,      0x00
    .equ S_RDY1,    0x08
    .equ S_STEP2,   0x10
    .equ S_RDY2,    0x18
    .equ S_STEP3,   0x20
    .equ S_DONE,    0x28
    .equ S_RES1,    0x30
    .equ S_RES2,    0x38
    .equ S_RES3,    0x40
    .equ S_CHK,     0x48
    .equ S_P4GO,    0x50
    .equ S_P4RDY,   0x58
    .equ S_P5GO,    0x60
    .equ S_P5RDY,   0x68
    .equ S_RES4,    0x70
    .equ S_RES5,    0x78

    .equ VAL_A,     0xAAAA0001
    .equ VAL_C,     0xCCCC0003
    .equ VAL_D,     0xDDDD0004

    # 打开 MPRV + MPP=S：让随后的 M 态访存按 S 特权翻译（不改特权级）。
    #   mstatus bit17 = MPRV，bits12:11 = MPP；先清 MPP 再置 MPRV|MPP[0]。
    .macro MPRV_ON
    csrr    t5, mstatus
    li      t6, -0x1801
    and     t5, t5, t6
    li      t6, 0x20800
    or      t5, t5, t6
    csrw    mstatus, t5
    .endm

    # 进度标记（卡死时看 SIG 0050=hart0 / 0058=hart1 停在哪一步）
    .macro M0 n
    li      a7, \n
    sd      a7, 0x50(s2)
    .endm
    .macro W1 n
    li      a7, \n
    sd      a7, 0x58(s6)
    .endm

    # 关 MPRV + MPP（回到 M 态 bare 访问；NC 轮询必须在 bare 下做）
    .macro MPRV_OFF
    csrr    t5, mstatus
    li      t6, -0x21801
    and     t5, t5, t6
    csrw    mstatus, t5
    .endm

_start:
    csrr    s0, mhartid
    li      t0, 4
    bltu    s0, t0, 1f
    li      t0, 0xDEAD0000
    or      t0, t0, s0
    li      t1, TOHOST
    sd      t0, 0(t1)
9:  j       9b

1:
    la      t0, trap_handler
    csrw    mtvec, t0

    # PMP 第 1 阶段：单条 TOR 覆盖 [0, 0x1_0000_0000)，L=0 / RWX。
    #   S 特权访问（MPRV + MPP=S）与 PTW 都受 PMP 检查，缺这条会全部 access fault。
    li      t0, 0x3FFFFFFFFF
    csrw    pmpaddr0, t0
    li      t0, 0x0F
    csrw    pmpcfg0, t0

    csrrsi  zero, MSMPR, 1          # MSMPR.SMPEN = 1（复位 0）
    bnez    s0, worker

# ---------------------------------------------------------------------------
# hart0：主核（改 PTE + 发跨核 sfence.vma）
# ---------------------------------------------------------------------------
master:
    li      s2, SIG_BASE
    li      t0, SYN
    sd      zero, S_GO(t0)
    sd      zero, S_RDY1(t0)
    sd      zero, S_STEP2(t0)
    sd      zero, S_RDY2(t0)
    sd      zero, S_STEP3(t0)
    sd      zero, S_DONE(t0)
    sd      zero, S_RES1(t0)
    sd      zero, S_RES2(t0)
    sd      zero, S_RES3(t0)
    sd      zero, S_CHK(t0)
    sd      zero, S_P4GO(t0)
    sd      zero, S_P4RDY(t0)
    sd      zero, S_P5GO(t0)
    sd      zero, S_P5RDY(t0)
    sd      zero, S_RES4(t0)
    sd      zero, S_RES5(t0)

    # ---- 三个数据页的初值（cacheable + shareable）----
    li      t1, PA_A
    li      t2, VAL_A
    sd      t2, 0(t1)
    li      t1, PA_C
    li      t2, VAL_C
    sd      t2, 0(t1)
    li      t1, PA_D
    li      t2, VAL_D
    sd      t2, 0(t1)

    # ---- 页表：VA_X(0x4000_0000) → root[1] → L1[0] → L0[0] → PA_A ----
    li      t0, ROOT_PT
    li      t1, (0x80004 << 10) | 0x01      # root[1] = 非叶 → 0x8000_4000
    sd      t1, 8(t0)
    li      t0, L1_PT
    li      t1, (0x80005 << 10) | 0x01      # L1[0]  = 非叶 → 0x8000_5000
    sd      t1, 0(t0)
    li      t0, L0_PT
    li      t1, (0x80006 << 10) | 0xCF      # L0[0]  = 叶 → 0x8000_6000（V|R|W|X|A|D）
    sd      t1, 0(t0)

    # ---- 代码桩初值（旧指令：addi a0,zero,1 ; ret）----
    li      t1, STUB
    li      t2, 0x0000806700100513
    sd      t2, 0(t1)

    # 页表写完 → fence 排空，再放行 hart1（NC 写一定在 PTE 落到 L2 之后）
    fence   rw, rw
    li      t0, SYN
    li      t6, 1
    sd      t6, S_GO(t0)
    M0      1

wait_rdy1:
    ld      a0, S_RDY1(t0)
    beqz    a0, wait_rdy1
    M0      2

    # ---- P2：L0[0] → PA_C，**不发 sfence**（hart1 应仍读旧值，观测）----
    li      t1, L0_PT
    li      t2, (0x80007 << 10) | 0xCF
    sd      t2, 0(t1)
    fence   rw, rw
    li      t0, SYN
    li      t6, 1
    sd      t6, S_STEP2(t0)
    M0      3

wait_rdy2:
    ld      a0, S_RDY2(t0)
    beqz    a0, wait_rdy2
    M0      4

    # ---- P3：L0[0] → PA_D，然后 sfence.vma（触发 DVM TLB-ALL 广播）----
    li      t1, L0_PT
    li      t2, (0x80008 << 10) | 0xCF
    sd      t2, 0(t1)
    fence   rw, rw
    M0      5
    sfence.vma x0, x0               # 本地 flush + 广播；EX 等全核 ack 才继续
    M0      6
    fence   rw, rw

    li      t0, SYN
    li      t6, 1
    sd      t6, S_STEP3(t0)
    sd      t6, S_P4GO(t0)          # 与 step3 同一拍放行：两者互不依赖
    M0      7

wait_rdy4:
    ld      a0, S_P4RDY(t0)
    beqz    a0, wait_rdy4
    M0      8

    # ---- P5：桩 → `addi a0,zero,2 ; ret`，fence.i 触发 PICI（op=2）广播 ----
    li      t1, STUB
    li      t2, 0x0000806700200513
    sd      t2, 0(t1)
    fence   rw, rw
    .word   0x0000100f              # fence.i（本地 clean+IALL + 广播给其余 hart）
    M0      9
    fence   rw, rw

    li      t0, SYN
    li      t6, 1
    sd      t6, S_P5GO(t0)

wait_rdy5:
    ld      a0, S_P5RDY(t0)
    beqz    a0, wait_rdy5
    M0      10

wait_done:
    ld      a0, S_DONE(t0)
    beqz    a0, wait_done

    # ---- 汇总 ----
    ld      a0, S_RES1(t0)          # P1
    ld      a1, S_RES2(t0)          # P2（观测）
    ld      a2, S_RES3(t0)          # P3
    ld      a3, S_CHK(t0)           # hart1 自检
    ld      a5, S_RES4(t0)          # P4 旧指令读值
    ld      a6, S_RES5(t0)          # P5 新指令读值
    li      t1, L0_PT
    ld      a4, 0(t1)               # 诊断：L0[0] 终值

    li      t1, SIG_BASE
    sd      a0, 0x00(t1)
    sd      a1, 0x08(t1)
    sd      a2, 0x10(t1)
    sd      a3, 0x18(t1)
    sd      a4, 0x20(t1)
    sd      a5, 0x28(t1)
    sd      a6, 0x30(t1)

    li      t2, VAL_A
    bne     a0, t2, fail_p1
    li      t2, VAL_D
    bne     a2, t2, fail_p3
    li      t2, 1
    bne     a5, t2, fail_p4
    li      t2, 2
    bne     a6, t2, fail_p5
    li      t2, 0xF
    bne     a3, t2, fail_chk
    j       pass

fail_p1:
    li      a5, 0xC0DED001          # P1：本核翻译读错（TLB 填充失败）
    j       fail_tohost
fail_p3:
    li      a5, 0xC0DED003          # P3：远端 sfence 没有让本核重走查
    j       fail_tohost
fail_p4:
    li      a5, 0xC0DED004          # P4：旧指令取指错（桩没进 L1I）
    j       fail_tohost
fail_p5:
    li      a5, 0xC0DED005          # P5：远端 fence.i 没有让本核重新取指
    j       fail_tohost
fail_chk:
    li      a5, 0xC0DED0C4          # hart1 自检失败
    j       fail_tohost

fail_tohost:
    li      t0, TOHOST
    sd      a5, 0(t0)
2:  j       2b

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
3:  j       3b

# ---------------------------------------------------------------------------
# hart1：被失效侧（全程不发 sfence.vma）
# hart2/hart3：空闲自旋（DVM 广播会打到它们，必须能回 ack）
#   自旋体不是单指令跳转：4 条 addi + 1 条 j，保证每轮都有提交边界。
# ---------------------------------------------------------------------------
worker:
    li      t0, 2
    bltu    s0, t0, w_hart1

spin_other:
    addi    t0, t0, 1
    addi    t1, t1, 1
    addi    t2, t2, 1
    addi    t3, t3, 1
10: j       spin_other

w_hart1:
    li      s6, SIG_BASE
    li      t0, SYN
w_go:
    ld      a0, S_GO(t0)
    beqz    a0, w_go
    W1      1

    # satp = Sv39，根表 = ROOT_PT（复位后本核 TLB 为空，无需本地 sfence）
    li      t0, 8
    slli    t0, t0, 60
    li      t1, (ROOT_PT >> 12)
    or      t0, t0, t1
    csrw    satp, t0

    # ---- P1：一次翻译读 → 填本核 DTLB ----
    MPRV_ON
    li      t2, VA_X
    ld      s1, 0(t2)
    MPRV_OFF
    li      t0, SYN
    sd      s1, S_RES1(t0)
    li      t6, 1
    sd      t6, S_RDY1(t0)
    W1      2

w_s2:
    ld      a0, S_STEP2(t0)
    beqz    a0, w_s2
    MPRV_ON
    li      t2, VA_X
    ld      s2, 0(t2)               # 命中旧 DTLB 项 → 旧值（观测）
    MPRV_OFF
    li      t0, SYN
    sd      s2, S_RES2(t0)
    li      t6, 1
    sd      t6, S_RDY2(t0)

w_s3:
    ld      a0, S_STEP3(t0)
    beqz    a0, w_s3
    MPRV_ON
    li      t2, VA_X
    ld      s3, 0(t2)               # 远端 sfence 之后：必须重走查 → 新值
    MPRV_OFF
    li      t0, SYN
    sd      s3, S_RES3(t0)
    W1      3

    # ---- P4：执行代码桩（此时 L1I 装的是旧指令 `addi a0,0,1`）----
w_s4:
    ld      a0, S_P4GO(t0)
    beqz    a0, w_s4
    li      t3, STUB
    jalr    ra, 0(t3)               # a0 = 1（旧指令）
    mv      s4, a0
    li      t0, SYN
    sd      s4, S_RES4(t0)
    li      t6, 1
    sd      t6, S_P4RDY(t0)
    W1      4

    # ---- P5：等 hart0 改桩 + fence.i（PICI 广播）后重新执行同一桩 ----
w_s5:
    ld      a0, S_P5GO(t0)
    beqz    a0, w_s5
    li      t3, STUB
    jalr    ra, 0(t3)               # a0 = 2（新指令；需要远端 IALL 才取得到）
    mv      s5, a0
    li      t0, SYN
    sd      s5, S_RES5(t0)
    li      t6, 1
    sd      t6, S_P5RDY(t0)
    W1      5

    # ---- 自检位图：bit0=P1、bit1=P3、bit2=P4、bit3=P5 ----
    li      t3, 0
    li      t1, VAL_A
    bne     s1, t1, 20f
    ori     t3, t3, 0x1
20: li      t1, VAL_D
    bne     s3, t1, 21f
    ori     t3, t3, 0x2
21: li      t1, 1
    bne     s4, t1, 22f
    ori     t3, t3, 0x4
22: li      t1, 2
    bne     s5, t1, 23f
    ori     t3, t3, 0x8
23: sd      t3, S_CHK(t0)
    li      t6, 1
    sd      t6, S_DONE(t0)
    j       w_end
w_end:
11: j       w_end

# ---------------------------------------------------------------------------
# 陷阱：任何 hart 意外 trap 都直接以 tohost 失败码收场，并把现场写进 signature
#   w24 = mcause、w26 = mepc、w28 = mhartid
# ---------------------------------------------------------------------------
trap_handler:
    csrr    t0, mcause
    csrr    t1, mepc
    csrr    t2, mhartid
    li      t3, SIG_BASE
    sd      t0, 0x60(t3)
    sd      t1, 0x68(t3)
    sd      t2, 0x70(t3)
    li      t0, TOHOST
    li      t1, 0xDEAD0002
    sd      t1, 0(t0)
12: j       12b
