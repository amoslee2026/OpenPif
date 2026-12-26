#=============================================================================
# m4_amo_coh.S —— M4-C2-5 litmus：跨核 AMO 原子性（4 hart × amoadd.w）
#
# 被测对象（plan/m4_plan.md C2-5 / C2-2e；R3S1 p.91–92「cacheable 锁由
# 硬件保证」）：
#   **4 个 hart 并发**对同一 cacheable+shareable 地址各做 100 次
#   `amoadd.w X, 1`。硬件的 AMO 若只在**本核**内串行（LSU 的阻塞式读-改-写），
#   多个核的读相位就会读到同一个旧值 ⇒ 丢失更新。
#
#   为什么必须是 4 hart（而不是 2 hart）: 2 个竞争者只能证明「互斥」；4 个竞争者
#   才会把令牌授予的**编号优先级**（`amo_req_sel` 取编号最小者）、
#   `admitted`/尾判据在多请求者下同时成立、以及「拿到令牌的 hart 与下一个候选
#   之间不漏放行/不重复放行」这些状态机分支全部打开。
#
# 判据（位图 bit0..bit3，0 = 全过；失败码 `0xC0DEA000 | bitmap`）:
#   C1 X 终值 == 400（= 4 × 100；丢失更新时 < 400，重复加时 > 400）
#   C2 4 个 hart 观察到的旧值总和 == 79800（= 0+1+…+399）。比 C1 强：即使终值
#      凑巧是 400，只要有一次两个 hart 读到同一个旧值，旧值集合就不是
#      {0..399} 的排列，和会偏离。
#   C3 4 个 hart 在全员 done 之后回读 X **都** == 400（最终值的跨核可见性）
#   C4 旧值平方和 == 21253400（= Σ_{i=0..399} i²）。二阶矩：和相同但集合不同的
#      情形（例如 0..399 换成有重复的排列）会被这条抓住。
#
# 为什么 4 个 hart 一定要**并发**:
#   若用 NC 令牌串行化，各核的 AMO 段永不重叠，丢失更新也测不出来。
#   `go` 是 NC 窗口里的单一放行字；放行后 4 个 hart 各自置 `ready[h]=1`，
#   然后每个 hart **等 4 个 ready 全齐**才进 AMO 循环 —— 保证 4 个循环真正重叠。
#   循环体内无任何同步。
#
# 存储器映射（RAM 1 MiB @ 0x8000_0000；NC 窗口 = 0x80002000..0x8000_2FFF）:
#   0x80002000  signature（32 × 32 bit，NC）
#   0x8000_1100  ready[4]（NC，软件维护，8 B/项）
#   0x8000_1140  done[4]（NC）
#   0x8000_1180  res[13]（NC）：res[0] 未用，res[1..4] = 各 hart 的旧值之和，
#                res[5..8] = 各 hart 在全员 done 后的 X 回读，
#                res[9..12] = 各 hart 的旧值平方和（仅供调试，signature 不收）
#   0x8000_1200  go（NC）
#   0x80001000  tohost（NC）
#   0x8000_4000  X（**cacheable + shareable**，64 B 行对齐）
#
# 所有参与的 hart 必须先把 `MSMPR.SMPEN` 置 1（R3S1 PDF p157；复位 0）——
# 否则本核不收监听，别的核的 AMO 写不会让本核的副本失效。
#
# 注：本 harness（`verification/tb/harness/openpif_cluster_main.cpp`）**不含 PLIC/CLINT**
# 哑设备，因此不能用 CLINT MSIP 唤醒从核；4 个 hart 都由复位释放后从同一
# 复位向量取指，靠 `mhartid` 分流 + NC 自旋握手（与 `m4_coh_mp` 同一套）。
#
# @spec-ref: plan/m4_plan.md C2-5（`m4_amo_coh`：4 hart × N 次自增，终值 4N）
# @spec-ref: spec/ip/isa.md §2.3（LSU 阻塞式读-改-写）
# @spec-ref: spec/design/mas_cluster.md §7.1（一致性序列；AMO 全局令牌 = C2-2e）
# @spec-ref: R3S1 p.91–92（shareable 页由硬件维护一致性）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ READY,    0x80001100
    .equ DONE,     0x80001140
    .equ RES,      0x80001180
    .equ GOBASE,   0x80001200
    .equ TOHOST,   0x80001000
    .equ XVAR,     0x80004000
    .equ MSMPR,    0x7f3
    .equ NADD,     100
    .equ NHART,    4

    # 进度标记（卡死时看 signature 尾部走到哪一步）：0x8000_1080 + 4*hart
    .equ PROG,     0x80002080
    .macro PROG_STEP hreg, val
    li      s7, PROG
    slli    s8, \hreg, 2
    add     s7, s7, s8
    li      s6, \val
    sw      s6, 0(s7)
    .endm

_start:
    csrr    s0, mhartid
    li      t0, NHART
    bltu    s0, t0, 1f
    li      t0, 0xDEAD0000
    or      t0, t0, s0
    li      t1, TOHOST
    sd      t0, 0(t1)
9:  j       9b
1:
    csrrsi  zero, MSMPR, 1             # MSMPR.SMPEN = 1（复位 0）
    bnez    s0, worker
    j       master

# ---------------------------------------------------------------------------
# hart0：主核——清场、放行，且**自己也是竞争者**，最后做总自检
# ---------------------------------------------------------------------------
master:
    PROG_STEP zero, 1
    li      t2, READY
    li      t3, DONE
    li      t4, RES
    li      t5, 0
    li      t6, NHART
1:  slli    a0, t5, 3
    add     a1, t2, a0
    sd      zero, 0(a1)                # ready[h] = 0
    add     a1, t3, a0
    sd      zero, 0(a1)                # done[h] = 0
    addi    t5, t5, 1
    blt     t5, t6, 1b

    li      t5, 0
    li      t6, 13
2:  slli    a0, t5, 3
    add     a1, t4, a0
    sd      zero, 0(a1)                # res[0..12] = 0
    addi    t5, t5, 1
    blt     t5, t6, 2b

    li      t5, GOBASE
    sd      zero, 0(t5)                # go = 0
    li      t6, XVAR
    sd      zero, 0(t6)                # X = 0
    fence   rw, rw                     # X/清场先落地，再放行（RVWMO 下需要显式顺序）
    li      t6, 1
    sd      t6, 0(t5)                  # go = 1
    PROG_STEP zero, 2

    li      t2, READY
    sd      t6, 0(t2)                  # ready[0] = 1
    j       barrier

# ---------------------------------------------------------------------------
# hart1..3：竞争者——等 go（避免与 hart0 的清场竞争），再置 ready
# ---------------------------------------------------------------------------
worker:
    PROG_STEP s0, 1
    li      t0, GOBASE
1:  ld      t1, 0(t0)                  # 等 go
    beqz    t1, 1b
    PROG_STEP s0, 2
    li      t2, READY
    slli    a0, s0, 3
    add     a0, t2, a0
    li      t1, 1
    sd      t1, 0(a0)                  # ready[h] = 1
    j       barrier

# ---------------------------------------------------------------------------
# 4 个 hart 共用的主体：ready 全齐 → AMO 循环 → done 全齐 → 回读 X
# ---------------------------------------------------------------------------
barrier:
    PROG_STEP s0, 3
    li      t2, READY
    li      t3, NHART
2:  li      t4, 0                      # 已就绪计数
    li      t5, 0
3:  slli    a0, t5, 3
    add     a0, t2, a0
    ld      a1, 0(a0)
    add     t4, t4, a1
    addi    t5, t5, 1
    blt     t5, t3, 3b
    blt     t4, t3, 2b                 # 4 个 ready 全 1 才继续
    PROG_STEP s0, 4

    # ---- AMO 循环：100 次 amoadd.w，累加观察到的旧值与旧值平方 ----
    li      t1, XVAR
    li      t2, NADD
    li      t3, 1
    li      s1, 0                      # 旧值之和
    li      s2, 0                      # 旧值平方和
4:  amoadd.w a0, t3, (t1)              # a0 = 旧值
    add     s1, s1, a0
    mul     a1, a0, a0
    add     s2, s2, a1
    addi    t2, t2, -1
    bnez    t2, 4b
    PROG_STEP s0, 5

    li      t4, RES
    addi    t5, s0, 1
    slli    t5, t5, 3
    add     t6, t4, t5
    sd      s1, 0(t6)                  # res[1+h] = 本 hart 旧值和
    addi    t5, s0, 9
    slli    t5, t5, 3
    add     t6, t4, t5
    sd      s2, 0(t6)                  # res[9+h] = 本 hart 旧值平方和

    li      t3, DONE
    slli    a0, s0, 3
    add     a0, t3, a0
    li      a1, 1
    sd      a1, 0(a0)                  # done[h] = 1
    PROG_STEP s0, 6

    # ---- 等 4 个 done 全齐 ----
    li      t2, DONE
    li      t3, NHART
5:  li      t4, 0
    li      t5, 0
6:  slli    a0, t5, 3
    add     a0, t2, a0
    ld      a1, 0(a0)
    add     t4, t4, a1
    addi    t5, t5, 1
    blt     t5, t3, 6b
    blt     t4, t3, 5b
    PROG_STEP s0, 7

    # ---- 回读 X（最终值的跨核可见性）----
    fence   rw, rw
    li      t1, XVAR
    ld      a2, 0(t1)
    li      t4, RES
    addi    t5, s0, 5
    slli    t5, t5, 3
    add     t6, t4, t5
    sd      a2, 0(t6)                  # res[5+h] = 本 hart 观察的 X
    PROG_STEP s0, 8

    bnez    s0, spin
    j       check

spin:
7:  j       7b

# ---------------------------------------------------------------------------
# hart0：汇总 4 个 hart 的观察值并自检
# ---------------------------------------------------------------------------
check:
    li      t4, RES
    li      s1, 0                      # 全体旧值总和
    li      s2, 0                      # 全体旧值平方和
    li      s3, 0                      # 回读异常标志
    li      t5, 0
1:  addi    t6, t5, 1
    slli    t6, t6, 3
    add     t6, t4, t6
    ld      a0, 0(t6)                  # res[1+t5]
    add     s1, s1, a0
    addi    t6, t5, 9
    slli    t6, t6, 3
    add     t6, t4, t6
    ld      a0, 0(t6)                  # res[9+t5]
    add     s2, s2, a0
    addi    t6, t5, 5
    slli    t6, t6, 3
    add     t6, t4, t6
    ld      a0, 0(t6)                  # res[5+t5]
    li      t6, 400
    beq     a0, t6, 2f
    li      s3, 1
2:  addi    t5, t5, 1
    li      t6, NHART
    blt     t5, t6, 1b

    li      t1, XVAR
    ld      a2, 0(t1)                  # X 终值（hart0 观察）
    li      t4, RES
    ld      a3, 48(t4)                 # res[6] = hart1 的回读

    # ---- 自检（各判据独立，不互相掩盖）----
    li      t6, 0                      # 位图
    li      t0, 400
    beq     a2, t0, 4f
    ori     t6, t6, 1                  # C1
4:  li      t0, 79800                  # 0+1+…+399
    beq     s1, t0, 5f
    ori     t6, t6, 2                  # C2
5:  beqz    s3, 6f
    ori     t6, t6, 4                  # C3
6:  li      t0, 21253400               # Σ_{i=0..399} i²
    beq     s2, t0, 7f
    ori     t6, t6, 8                  # C4
7:
    li      t1, SIG_BASE
    sd      a2, 0x00(t1)               # X 终值（hart0 观察）
    sd      s1, 0x08(t1)               # 4 hart 旧值总和
    sd      a3, 0x10(t1)               # X 终值（hart1 回读）
    sd      t6, 0x18(t1)               # 位图（0 = 全过）
    sd      s2, 0x20(t1)               # 4 hart 旧值平方和

    bnez    t6, fail
    j       pass

fail:
    li      t0, TOHOST
    li      t1, 0xC0DEA000
    or      t1, t1, t6
    sd      t1, 0(t0)
8:  j       8b

pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
    PROG_STEP zero, 9
9:  j       9b
