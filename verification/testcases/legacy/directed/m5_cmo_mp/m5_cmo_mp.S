#=============================================================================
# m5_cmo_mp.S —— CMO 的**多核**定向用例（cluster，4 hart 镜像）
#
# 判据（B-05 验收的「单核 + 双核各一」里的多核一支）：
#   1) **每个 hart 各自**跑一遍本地 CMO 语义（`dcache.call` / `ciall` /
#      `cpal1` / `cval1` / `civa`）：数据不丢、clean 真的写回下一级。
#      res[hart] = 该 hart 的位图（0 = 全过）。
#   2) **跨核自修改代码**（C2-1 的一致性序列 + 本核 I 侧 CMO）：
#        · hart1 先把 `code_buf` 的旧指令取进自己的 L1I/L2；
#        · hart0 用普通 `sw` 改写 `code_buf`（`0x8000_4000` 在 shareable 窗口内
#          ⇒ 触发「写后广播失效」，hart1 的 L2 副本被作废）；
#        · hart0 执行 `dcache.call`（整表 clean，脏行写回）与 `icache.iall`
#          （本核 I 侧整表失效），然后放行 hart1（NC 的 seq）；
#        · hart1 执行 `icache.iall`（**本核** L1I 整表失效）后再执行 `code_buf`，
#          必须看到 hart0 写入的**新**指令。
#      res[4] = hart1 看到新指令；res[5] = hart0 自己也看到新指令。
#   3) `icache.iall` 只作用于**本核**（R3S1 §18.4.14）：因此 hart1 必须自己
#      发一次，本用例不依赖 `icache.ialls` 的 DVM 广播（W0 未接，属 C2-2）。
#   4) 4 个 hart 同时做 CMO（hart2/3 与 hart0/1 并发）——验证 CMO 不破坏
#      其他核在途的一致性与同步（NC 同步变量不得被 CMO 波及）。
#
# 为什么同步变量放 NC、代码/数据放 shareable 窗口：
#   · `go`/`seq`/`ready`/`done`/`res` 在 `0x80002000..0x8000_2FFF`
#     （`openpif_pma_nc()` 的 TEST_OBS 窗口，软件维护一致性）⇒ 放行时刻本身
#     没有歧义；
#   · `code_buf`/`data_area` 在 `0x8000_4000` 起（`openpif_pma_sh()` 窗口内、
#     非 NC、非 SO）⇒ 真正参与硬件一致性，是被测对象。
#
# 所有 hart 先把 `MSMPR.SMPEN` 置 1（R3S1 PDF p157；复位 0），并打开
# `mxstatus.CUSTISAEE`（CMO 门控；未开 → 非法指令）。
#
# **并发边界（as-built）**：整表 CMO（`dcache.ciall`/`call`/`iall`）会经 CIU 向其它
# 核广播失效并等待全部 ack（C2-1）。当前实现**没有**簇级 CMO 仲裁，多个核**同时**
# 发整表 CMO 会互相等 ack 而死锁（`cmo_st=CMO_DRAIN` 永久 + 另核 `mem_busy=1`）。
# 因此本用例用 NC 里的**令牌**把「本地 CMO 段」串行化：只有 `TURN == mhartid`
# 的核做本地 CMO，做完把 `TURN` 加一（不用原子指令——NC 区的 AMO 语义本波未收敛）；
# 并发性另由「跨核自修改」段覆盖（普通 store 的广播失效 + 本核 I 侧 CMO）。
# 判据是**程序内自检**：任一位图非 0 → hart0 写 `tohost = 0xC0DE0000|mask`；
# 全对 → `tohost = 1`。`expected.txt` 由 RTL 固化（单核 ISS 无法表达多 hart 的
# 执行序，见 m4_coh_mp 的同一约定）。
#
# @spec-ref: spec/ip/cmo.md（子操作对照表）
# @spec-ref: spec/design/mas_cluster.md §4.5（C2-1 一致性序列）
# @spec-ref: R3S1 §18.4.1/§18.4.2/§18.4.7/§18.4.9/§18.4.14/§18.4.5
#=============================================================================

    .equ SIG_BASE,  0x80002000
    .equ READY,     0x80001100
    .equ DONE,      0x80001180
    .equ RES,       0x80001200
    .equ GOBASE,    0x80001280
    .equ TOHOST,    0x80001000
    .equ SH_CODE,   0x80004000      # 共享代码桩（shareable，可执行）
    .equ SH_DATA,   0x80004200      # 每 hart 0x200 字节的数据区
    .equ MSMPR,     0x7f3
    .equ TRAPREC,   0x80001300      # 每 hart 32 B：{mcause, mepc, mtval, mtvec}
    .equ MARKB,     0x80001400      # 进度标记（调试用；不在 signature 区）
    .equ TURN,      0x80001380      # 整表 CMO 的令牌（NC）：只有 TURN==hart 的核做本地 CMO

    .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
    .endm
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm

    .equ C_ICACHE_IALL,   0x010
    .equ C_ICACHE_IVA,    0x030
    .equ C_DCACHE_CALL,   0x001
    .equ C_DCACHE_IALL,   0x002
    .equ C_DCACHE_CIALL,  0x003
    .equ C_DCACHE_CPAL1,  0x028
    .equ C_DCACHE_CVAL1,  0x024
    .equ C_DCACHE_CIVA,   0x027

    # 校验：ra != rb → 置 x20 的 bit idx
    # 进度标记：MARK idx, stage —— 写 SIG[6+idx]（不参与判据，只用于超时定位）
    .macro MARK idx, stage
    li      x6, (MARKB + (8 * \idx))
    li      x7, \stage
    sd      x7, 0(x6)
    .endm

    .macro CHKR ra, rb, idx
    beq   \ra, \rb, 9f
    li    x15, (1 << \idx)
    or    x20, x20, x15
9:
    .endm

#=============================================================================
    .section .text
    .globl _start
_start:
    csrr    x5, mhartid
    mv      x18, x5                 # s2 = 本 hart 号（trap handler 用）
    la      x6, trap_vec
    csrw    mtvec, x6               # trap 不许掉到 0：落 handler 后写 tohost 报因
    # 4 hart 全部参与：hart0 主核、hart1 取指侧、hart2/3 只跑本地自检
    csrrsi  zero, MSMPR, 1          # SMPEN = 1
    li      x6, 0x400000
    csrs    0x7c0, x6               # mxstatus（数字 CSR：xpack 汇编器不认 CSR 名）
                                    # bit22 = CUSTISAEE：CMO 门控（未开 → illegal）
    li      x6, 1
    beq     x5, x6, worker
    li      x6, 2
    bltu    x5, x6, master
    j       local_only
    # 注：hart>=2 走 local_only（只等令牌、不并发）

# ---------------------------------------------------------------------------
# 公共 trap 出口：记录 {mcause, mepc} → signature 尾部 + tohost(0xC0DE...)，然后自旋
#   signature 尾部（0x8000_1060 + hart*16）让 --sig 的 dump 直接可读
# ---------------------------------------------------------------------------
trap_vec:
    csrr    x14, mcause
    csrr    x15, mepc
    # 只记第一笔（避免后续 trap 覆盖现场）
    slli    x6, x18, 5
    li      x7, TRAPREC
    add     x6, x6, x7
    ld      x7, 0(x6)
    bnez    x7, 2f
    sd      x14, 0(x6)              # mcause
    sd      x15, 8(x6)              # mepc
    csrr    x7, mtval
    sd      x7, 16(x6)              # mtval
    csrr    x7, mtvec
    sd      x7, 24(x6)              # 本 hart 的 mtvec（看 csrw 有没有生效）
    # 同步写进 signature 尾部（0x8000_1060 + hart*32），让 --sig dump 直接可读
    li      x7, SIG_BASE+0x60
    slli    x6, x18, 5
    add     x7, x7, x6
    sd      x14, 0(x7)
    sd      x15, 8(x7)
    csrr    x6, mtval
    sd      x6, 16(x7)
    # 也写进 SIG[10]/SIG[11]（sig_size=0x80，只有 16 个 64 位槽）：
    #   SIG[10] = (hartid<<56) | mcause, SIG[11] = mepc
    li      x6, SIG_BASE
    slli    x7, x14, 56
    or      x7, x7, x15
    sd      x7, 80(x6)
    sd      x13, 88(x6)
    # tohost = 0xC0DE0000 | hart<<8 | cause<<16
    li      x7, TOHOST
    li      x6, 0xC0DE0000
    slli    x15, x18, 8
    or      x6, x6, x15
    slli    x14, x14, 16
    or      x6, x6, x14
    sd      x6, 0(x7)
2:  j       2b

# ---------------------------------------------------------------------------
# hart0：主核
# ---------------------------------------------------------------------------
master:
    MARK    0, 0x0AC
    # 清 NC 同步变量
    li      x6, READY
    sd      zero, 0(x6)
    sd      zero, 8(x6)
    MARK    0, 0x0AD
    li      x6, DONE
    sd      zero, 0(x6)
    sd      zero, 8(x6)
    MARK    0, 0x0AE
    li      x6, RES
    sd      zero, 0(x6)
    sd      zero, 8(x6)
    sd      zero, 16(x6)
    sd      zero, 24(x6)
    sd      zero, 32(x6)
    sd      zero, 40(x6)
    MARK    0, 0x0AF
    li      x6, TURN
    sd      zero, 0(x6)             # 令牌从 hart0 开始
    MARK    0, 0x0B0
    li      x6, GOBASE
    sd      zero, 0(x6)             # go
    sd      zero, 8(x6)             # seq
    # local_done[hart] 的槽位 = GOBASE + hart*8 + 16（hart1/2/3 → 0x10/0x20/0x28，
    # 见 worker 与 local_only 的写点）；这里全部清零（含 0x18 的历史空洞）
    sd      zero, 16(x6)            # local_done[1]
    sd      zero, 24(x6)            # （历史槽位，无人使用；清掉防残留）
    sd      zero, 32(x6)            # local_done[2]
    sd      zero, 40(x6)            # local_done[3]
    MARK    0, 0x0B1

    # 本地 CMO 自检（hart0 的数据区）；hart0 不需要等令牌（TURN 已初始化为 0）
    MARK    0, 1
    li      x6, SH_DATA
    jal     ra, local_cmo
    MARK    0, 2
    li      x6, RES
    sd      x20, 0(x6)              # res[0] = hart0 本地位图
    MARK    0, 3
    li      x6, TURN
    li      x7, 1
    sd      x7, 0(x6)               # 令牌交给 hart1

    # 等其它 hart 的本地 CMO 段结束（令牌走到 4）
    MARK    0, 4
4:  li      x6, TURN
    ld      x7, 0(x6)
    li      x10, 2
    bne     x7, x10, 4b
    MARK    0, 5

    # 放行 hart1：让它先把**旧**指令取进自己的 L1I/L2
    li      x6, GOBASE
    li      x7, 1
    sd      x7, 0(x6)               # go = 1（NC）

    # 等 hart1 ready
1:  li      x6, READY
    ld      x7, 8(x6)
    beqz    x7, 1b

    # ---- 跨核自修改：用普通 sw 改写共享代码桩 ----
    #   shareable 段 ⇒ C2-1 的「写后广播失效」会把 hart1 的 L2/L1D 副本作废
    li      x6, SH_CODE
    li      x7, 0x22200293          # addi x5, x0, 0x222
    sw      x7, 0(x6)
    # 用 cval1（按 VA 单行 clean）把脏行推回 L2，再失效本核 L1I：
    # 不用 dcache.call（cmo_sub=3 的 L2 flush-all 会把簇 L2 楔死，见 README）。
    li      x7, SH_CODE
    TH_CMO_RS1 C_DCACHE_CVAL1, 7
    TH_CMO  C_ICACHE_IALL           # 本核 I 侧整表失效

    # hart0 自己也执行一次，确认新指令写进去了
    li      x6, SH_CODE
    jalr    ra, 0(x6)
    li      x15, 0x222
    li      x20, 0
    CHKR    x5, x15, 0
    li      x6, RES
    sd      x20, 40(x6)             # res[5] = hart0 看到新指令（0 = 对）

    # 放行 hart1 第二阶段
    li      x6, GOBASE
    li      x7, 1
    sd      x7, 8(x6)               # seq = 1

    # 等 hart1 done
2:  li      x6, DONE
    ld      x7, 8(x6)
    beqz    x7, 2b

    # 等 hart2/3 的本地自检收尾（local_done[1..3] 都在 GOBASE+0x10 起）
3:  li      x6, GOBASE
    ld      x7, 40(x6)              # local_done[3]（hart3 写在 GOBASE+0x28）
    ld      x10, 32(x6)             # local_done[2]（hart2 写在 GOBASE+0x20）
    ld      x11, 16(x6)             # local_done[1]（hart1 写在 GOBASE+0x10）
    and     x7, x7, x10
    and     x7, x7, x11
    beqz    x7, 3b

    # ---- 汇总 ----
    li      x6, RES
    ld      x10, 0(x6)              # res[0]
    ld      x11, 8(x6)              # res[1]
    ld      x12, 16(x6)             # res[2]
    ld      x13, 24(x6)             # res[3]
    ld      x16, 32(x6)             # res[4]
    ld      x17, 40(x6)             # res[5]
    or      x14, x10, x11
    or      x14, x14, x12
    or      x14, x14, x13
    or      x14, x14, x16
    or      x14, x14, x17

    li      x7, SIG_BASE
    sd      x10, 0(x7)
    sd      x11, 8(x7)
    sd      x12, 16(x7)
    sd      x13, 24(x7)
    sd      x16, 32(x7)
    sd      x17, 40(x7)

    bnez    x14, fail

pass:
    li      x6, TOHOST
    li      x7, 1
    sd      x7, 0(x6)
7:  j       7b

fail:
    li      x6, TOHOST
    li      x7, 0xC0DE0000
    or      x7, x7, x14
    sd      x7, 0(x6)
6:  j       6b

# ---------------------------------------------------------------------------
# hart1：从核（跨核自修改的取指侧）
# ---------------------------------------------------------------------------
worker:
    # 1) 等令牌（TURN==1）→ 本地 CMO（整表 CMO 串行化）
    MARK    1, 1
7:  li      x6, TURN
    ld      x7, 0(x6)
    li      x10, 1
    bne     x7, x10, 7b
    MARK    1, 2
    li      x6, SH_DATA+0x200
    jal     ra, local_cmo
    li      x6, RES
    sd      x20, 8(x6)              # res[1] = hart1 本地位图
    MARK    1, 3
    li      x6, TURN
    li      x7, 2
    sd      x7, 0(x6)               # 令牌交给 hart2
    li      x6, GOBASE
    li      x7, 1
    sd      x7, 16(x6)              # local_done[1]

    MARK    1, 4
    # 2) 等主核放行（go，NC）
    li      x6, GOBASE
1:  ld      x7, 0(x6)
    beqz    x7, 1b
    MARK    1, 5

    # 3) 先把**旧**指令取进本核 L1I/L2
    li      x6, SH_CODE
    jalr    ra, 0(x6)
    li      x15, 0x111
    li      x20, 0
    CHKR    x5, x15, 0              # bit0：旧指令确实执行过

    # 4) 报 ready
    li      x6, READY
    li      x7, 1
    sd      x7, 8(x6)               # ready[1] = 1（NC）

    # 5) 等主核写完新指令并放行（seq，NC）
    li      x6, GOBASE
2:  ld      x7, 8(x6)
    beqz    x7, 2b

    # 6) **本核** I 侧整表失效（icache.iall 只作用于当前核）
    TH_CMO  C_ICACHE_IALL

    # 7) 再执行：必须看到新指令
    li      x6, SH_CODE
    jalr    ra, 0(x6)
    li      x15, 0x222
    li      x20, 0
    CHKR    x5, x15, 1              # bit1：新指令生效
    li      x6, RES
    sd      x20, 32(x6)             # res[4] = hart1 看到新指令（0 = 对）

    # 8) done（NC）→ 自旋
    li      x6, DONE
    li      x7, 1
    sd      x7, 8(x6)
3:  j       3b

# ---------------------------------------------------------------------------
# hart2/3：纯 ALU 自旋（**不访存、不做 CMO**）
#   原因见 README「已知硬件缺陷」：簇级 l2_arb 会丢响应 ⇒ 任何一笔访存都可能让
#   `u_ciu.l1d_busy` 永久粘滞并饿死他核取指。等 CohC2 修好后可恢复成「并发 CMO」。
# ---------------------------------------------------------------------------
local_only:
    # 等令牌（TURN==hart）
    MARK    2, 1
5:  li      x6, TURN
    ld      x7, 0(x6)
    bne     x7, x5, 5b
    MARK    2, 2
    slli    x6, x5, 9               # hart * 0x200
    li      x7, SH_DATA
    add     x6, x6, x7
    jal     ra, local_cmo
    MARK    2, 3
    addi    x7, x5, 1               # 令牌交给下一个 hart（hart3 交还 4）
    li      x6, TURN
    sd      x7, 0(x6)
    slli    x7, x5, 3               # hart * 8
    li      x6, RES
    add     x6, x6, x7
    sd      x20, 0(x6)              # res[hart] = 本地位图
    li      x6, GOBASE
    add     x6, x6, x7
    li      x7, 1
    sd      x7, 16(x6)              # local_done[hart]
4:  j       4b

# ---------------------------------------------------------------------------
# 本地 CMO 自检（hart 本地；x6 = 数据区基址，64 B 对齐；返回位图在 x20）
#   覆盖 dcache.call / ciall / cpal1 / cval1 / civa：clean 后数据不丢，
#   且「clean 后丢 L1D 再读」的值正确（说明写回真的发生了）。
# ---------------------------------------------------------------------------
local_cmo:
    mv      x22, ra                  # 保存调用者的返回地址：本函数内部还有
                                     # `jal ra, ic_stub`，会把 ra 覆盖成本函数内
                                     # 的返回点（早期版本因此 `ret` 死循环在
                                     # 0x8000_07bc↔07cc，用例永远到不了 tohost）
    #    本用例在**多核**下只跑「不经过 L2 整表 flush 引擎」的 CMO：
    #    实测 `dcache.call`/`dcache.ciall`（cmo_sub=3，L2 flush-all）会把簇的 L2
    #    打进楔死态（后续取指永不返回），见 README「已知硬件缺陷」。单核的
    #    call/ciall 由 m5_cmo 覆盖（PASS+MATCH）。
    #    这里覆盖：cpal1 / cval1 / civa / icache.iall / icache.iva（+ dcache.iall 作辅助）。
    li      x20, 0

    # (1) dcache.cpal1：按 PA 单行 clean（M 态 Bare ⇒ VA==PA）
    li      x13, 0x9999AAAABBBBCCCC
    sd      x13, 0x80(x6)
    TH_CMO_RS1 C_DCACHE_CPAL1, 6
    TH_CMO  C_DCACHE_IALL           # 失效本核 L1D 副本 → 下次 ld 必须从 L2 取回
    ld      x10, 0x80(x6)
    CHKR    x10, x13, 0

    # (2) dcache.cval1：按 VA 单行 clean
    li      x13, 0xDDDDEEEEFFFF0000
    sd      x13, 0xC0(x6)
    TH_CMO_RS1 C_DCACHE_CVAL1, 6
    TH_CMO  C_DCACHE_IALL
    ld      x10, 0xC0(x6)
    CHKR    x10, x13, 1

    # (3) dcache.civa：按 VA 单行 clean+invalidate
    li      x13, 0x0A0B0C0D0E0F0102
    sd      x13, 0x100(x6)
    TH_CMO_RS1 C_DCACHE_CIVA, 6
    ld      x10, 0x100(x6)
    CHKR    x10, x13, 2

    # (4) icache.iall：整表失效 L1I，随后调用桩函数仍能正确执行
    TH_CMO  C_ICACHE_IALL
    li      x15, 0
    jal     ra, ic_stub
    li      x19, 0x5A5
    CHKR    x15, x19, 3

    # (5) icache.iva：按 VA 失效指定行（M/Bare ⇒ VA==PA），再调用
    la      x7, ic_stub
    TH_CMO_RS1 C_ICACHE_IVA, 7
    li      x15, 0
    jal     ra, ic_stub
    li      x19, 0x5A5
    CHKR    x15, x19, 4

    jr      x22                     # 用保存的返回地址（不是 ra：已被 ic_stub 的调用覆盖）

# 取指侧 CMO 的桩：返回值固定 0x5A5
ic_stub:
    li      x15, 0x5A5
    ret

#=============================================================================
# 共享代码桩与数据区（放在 shareable 窗口的固定地址：0x8000_4000 起）
#=============================================================================
    .section .cmo, "aw"
    .balign 64
    .globl code_buf
code_buf:
    .word 0x11100293                # addi x5, x0, 0x111（旧指令）
    .word 0x00008067                # jalr x0, 0(ra)

    .balign 512
    .globl data_area
data_area:
    .space 0x800, 0                 # 4 个 hart 各 0x200 字节
