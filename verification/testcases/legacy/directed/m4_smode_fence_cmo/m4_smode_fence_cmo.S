#=============================================================================
# m4_smode_fence_cmo.S —— M4-C2-2：S 态下 fence / CMO / 同步指令的**许可与陷阱**
#
# 口径来源（手册**有**覆盖，逐条可查；不是本仓推定）:
#   · `spec/ip/isa.md` §2.10「执行权限」：R3S1 表 3.9 的 18 条 Cache 指令
#     **全部为 M/S 态**；U 态非法（`UCME=1` 时 4 条例外）。⇒ S 态执行
#     `th.dcache.*` 合法、**不陷阱**。
#   · `spec/ip/isa.md` §2.11 / `spec/ip/csr.md` §3.2：`fence`/`fence.i`
#     无特权限制；`sync` 族（`sync`/`sync.s`/`sync.i`/`sync.is`）对 M/S/U
#     全开，只受 `mxstatus.CUSTISAEE` 门控。
#   · `spec/ip/csr.md` §3.2 + RISC-V Priv §3.1.6.2：**`mstatus.TVM=1` 时
#     S 态执行 `sfence.vma` ⇒ 非法指令**（本核实现见 `openpif_core.sv`
#     `ex_priv_illegal` 的 `ex_is_sfence_q` 条件）。
#   · 同上 + Priv §3.3.3：**`mstatus.TW=1` 时 S/U 态 `wfi` ⇒ 非法指令**。
#   · `spec/ip/csr.md` §3.1：`msmpr`（0x7F3，M-RW）从 S 态访问 ⇒ 非法指令。
#   · `spec/ip/exceptions.md` §2.5（R3S1 表 5.2）：cause 2 的 `mtval` =
#     **指令编码**。
#
# 判据（位图，0 = 全过；失败码 0xC0DEF000|bitmap）:
#   bit0 出现**非预期** trap（mcause 不是上面约定的 2/9，或没设预期标记）
#   bit1 阶段 1（S 态）执行 CMO 之后 X 仍完好
#   bit2 阶段 2（TVM=1/TW=1）执行 CMO 之后 X 仍完好（CMO 不受 TVM/TW 约束）
#   bit3 `sfence.vma`（S 态 + TVM=1）⇒ mcause=2 且 mtval=0x12000073
#   bit4 `wfi`（S 态 + TW=1）⇒ mcause=2 且 mtval=0x10500073
#   bit5 S 态读 `msmpr`（0x7F3）⇒ mcause=2 且 mtval=0x7F3022F3
#   bit6 hart1（M 态）写的共享值对 S 态 hart0 可见（SMPEN=1 下的一致性）
#   bit7 观测到的非法指令 trap 计数恰好 == 3（多/少都算红）
#
# 两阶段怎么来的：阶段 1 用 TVM=0 证明「S 态 CMO/fence/sfence.vma 全部静默
# 合法」；随后 S 态 `ecall` 回 M，M 态置 TVM=1+T​W=1 再 mret 回 S（同一 hart，
# 不依赖其它核），阶段 2 证明「该陷阱的都陷阱」。
#
# 指令编码（`.word`，工具链不必认识 XTheadCmo）:
#   th.dcache.cva  = 0x0250_000b | rs1<<15      （R3S1 §18.4.8）
#   th.dcache.iva  = 0x0260_000b | rs1<<15      （§18.4.9）
#   th.dcache.civa = 0x0270_000b | rs1<<15      （§18.4.5）
#   th.dcache.iall = 0x0020_000b                （§18.4.2）
#   sync           = 0x0180_000b / sync.i = 0x01a0_000b（isa.md §2.11）
#
# 存储器映射（RAM 1 MiB @ 0x8000_0000；NC 窗口 0x80002000..0x8000_2FFF）:
#   0x80002000  signature（SIG[0..11]）
#   0x8000_1100  握手（NC）：DATA_RDY（hart1 → hart0）
#   0x80001000  tohost（NC）
#   0x8000_4000  X（cacheable + shareable）
#
# @spec-ref: spec/ip/isa.md §2.10（Cache 指令特权）/§2.11（sync 族）
# @spec-ref: spec/ip/csr.md §3.1（CSR 地址权限）/§3.2（TVM/TW/TSR）
# @spec-ref: spec/ip/exceptions.md §2.5（mtval 规则，R3S1 表 5.2）
# @spec-ref: spec/design/mas_lpm.md §6.2（MSMPR）/R3S1 p157（SMPEN）
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ SYN,      0x80001100
    .equ TOHOST,   0x80001000
    .equ XVAR,     0x80004000
    .equ MSMPR,    0x7f3
    .equ MXSTATUS, 0x7c0
    .equ VX,       0x5A5A0001

    .equ ENC_SFENCE, 0x12000073
    .equ ENC_WFI,    0x10500073
    .equ ENC_CSRR_MSMPR, 0x7F3022F3     # csrr t0, 0x7f3 ⇒ csrrs t0, 0x7f3, x0

    .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
    .endm
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm

    .equ C_DCACHE_IALL,  0x002
    .equ C_DCACHE_CVA,   0x025
    .equ C_DCACHE_IVA,   0x026
    .equ C_DCACHE_CIVA,  0x027

_start:
    csrr    s0, mhartid
    li      t0, 4
    bltu    s0, t0, boot
zzz:
    j       zzz
boot:
    csrrsi  zero, MSMPR, 1              # SMPEN = 1（复位 0；本 hart 收监听）
    li      t0, 0x400000                # mxstatus.CUSTISAEE（CMO 门控）
    csrs    MXSTATUS, t0
    bnez    s0, helper_h1

# ---------------------------------------------------------------------------
# hart0：主体（M 态准备 → S 态两阶段）
# ---------------------------------------------------------------------------
master:
    li      s4, 0                       # x20：位图
    li      s2, SIG_BASE                # x18
    li      s3, XVAR                    # x19（CMO 的 rs1）
    li      s5, SYN                     # x21
    li      s11, 0                      # x27：预期 trap 标记

    # 清 signature / 握手
    li      t0, 0
1:  sw      zero, 0(s2)
    addi    s2, s2, 4
    addi    t0, t0, 1
    li      t1, 16
    blt     t0, t1, 1b
    li      s2, SIG_BASE
    sd      zero, 0(s5)

    la      t0, trap_handler
    csrw    mtvec, t0

    # PMP：单条 TOR 覆盖 [0, 2^38)，L=0/RWX ⇒ S 态访存不被拦
    li      t0, 0x3FFFFFFFFF
    csrw    pmpaddr0, t0
    li      t0, 0x0F
    csrw    pmpcfg0, t0

    # mstatus：MPP=S(01)、MPIE=1、清 TVM/TW/TSR
    csrr    t0, mstatus
    li      t1, -0x701880               # ~(TSR|TW|TVM|MPP|MPIE)
    and     t0, t0, t1
    li      t1, 0x880                   # MPP=01(S, bit11) | MPIE (bit7)
    or      t0, t0, t1
    csrw    mstatus, t0
    la      t0, s1_entry
    csrw    mepc, t0
    mret

# ---------------------------------------------------------------------------
# 阶段 1：S 态，TVM=0 / TW=0
# ---------------------------------------------------------------------------
s1_entry:
    # (a) fence 族 + sync 族（S 态合法）
    fence   rw, rw
    fence.i
    .word   0x0180000b                  # sync
    .word   0x01a0000b                  # sync.i

    # (b) CMO 四条（R3S1 §18.4：M/S 态合法）
    TH_CMO_RS1 C_DCACHE_CVA, 19
    TH_CMO_RS1 C_DCACHE_IVA, 19
    TH_CMO_RS1 C_DCACHE_CIVA, 19
    TH_CMO  C_DCACHE_IALL

    # S 态先读一次 X（建立基线：此读**先于** hart1 的写，故应读到 0）
    ld      a0, 0(s3)
    sw      a0, 0x00(s2)                # SIG[0]
    li      t1, 1
    sd      t1, 8(s5)                   # S_RDY：放行 hart1 去写 X

    # (c) sfence.vma 在 TVM=0 下合法
    sfence.vma x0, x0

    # (d) 等 hart1（M 态）写好共享值
w_data:
    ld      a0, 0(s5)
    beqz    a0, w_data

    # (e) 读回：CMO 之后 X 仍完好，且 M 态的写可见
    ld      a0, 0(s3)
    sw      a0, 0x04(s2)                # SIG[1]
    li      t1, VX
    beq     a0, t1, p1_ok
    ori     s4, s4, (1 << 1)            # bit1
p1_ok:
    beq     a0, t1, p1_x
    ori     s4, s4, (1 << 6)            # bit6（跨核可见性）
p1_x:
    # (f) 回 M 换配置
    li      s11, 9
    ecall

# ---------------------------------------------------------------------------
# 阶段 2：S 态，TVM=1 / TW=1
# ---------------------------------------------------------------------------
s2_entry:
    # CMO 仍必须静默合法（CMO 不在 TVM/TW 的拦截面内）
    TH_CMO_RS1 C_DCACHE_CVA, 19
    TH_CMO_RS1 C_DCACHE_IVA, 19
    TH_CMO_RS1 C_DCACHE_CIVA, 19
    fence   rw, rw
    fence.i

    ld      a0, 0(s3)
    sw      a0, 0x08(s2)                # SIG[2]
    li      t1, VX
    beq     a0, t1, p2_ok
    ori     s4, s4, (1 << 2)            # bit2
p2_ok:
    # ---- 三个应陷阱的序列 ----
    li      s11, 1
    sfence.vma x0, x0                   # TVM=1 ⇒ mcause=2
    li      s11, 2
    wfi                                 # TW=1  ⇒ mcause=2
    li      s11, 3
    csrr    t0, 0x7f3                   # M 态 CSR ⇒ mcause=2

    # ---- 收尾：再读一次 X（陷阱不该破坏数据）----
    ld      a0, 0(s3)
    li      t1, VX
    beq     a0, t1, finish
    ori     s4, s4, (1 << 2)
finish:
    lw      t1, 0x10(s2)                # illegal trap 计数
    li      t2, 3
    beq     t1, t2, bit_done
    ori     s4, s4, (1 << 7)            # bit7
bit_done:
    sw      s4, 0x0c(s2)                # SIG[3] = 位图
    bnez    s4, fail
    li      t1, TOHOST
    li      t2, 1
    sd      t2, 0(t1)
fpass:
    j       fpass

fail:
    li      t1, TOHOST
    li      t2, 0xC0DEF000
    or      t2, t2, s4
    sd      t2, 0(t1)
ffail:
    j       ffail

# ---------------------------------------------------------------------------
# 公共 trap 出口（M 态）
#   预期标记 s11：0=不得 trap / 1=sfence.vma / 2=wfi / 3=msmpr 读 / 9=S 态 ecall
# ---------------------------------------------------------------------------
trap_handler:
    csrr    t0, mcause
    csrr    t1, mepc
    li      t3, 2
    beq     t0, t3, h_ill
    li      t3, 9
    beq     t0, t3, h_ecall
    j       h_bad

h_ill:
    beqz    s11, h_bad
    li      t3, SIG_BASE
    lw      t4, 0x10(t3)                # 非法指令 trap 计数
    addi    t4, t4, 1
    sw      t4, 0x10(t3)
    csrr    t5, mtval
    li      t4, 1
    beq     s11, t4, h_c1
    li      t4, 2
    beq     s11, t4, h_c2
    li      t4, 3
    beq     s11, t4, h_c3
    j       h_bad
h_c1:
    sw      t5, 0x14(t3)                # mtval（sfence.vma）
    sw      t1, 0x20(t3)                # mepc
    li      t4, ENC_SFENCE
    beq     t5, t4, h_ok
    ori     s4, s4, (1 << 3)
    j       h_ok
h_c2:
    sw      t5, 0x18(t3)
    li      t4, ENC_WFI
    beq     t5, t4, h_ok
    ori     s4, s4, (1 << 4)
    j       h_ok
h_c3:
    sw      t5, 0x1c(t3)
    li      t4, ENC_CSRR_MSMPR
    beq     t5, t4, h_ok
    ori     s4, s4, (1 << 5)
h_ok:
    li      s11, 0
    addi    t1, t1, 4                   # 跳过该指令
    csrw    mepc, t1
    mret

h_ecall:
    li      t3, 9
    bne     s11, t3, h_bad
    li      s11, 0
    csrr    t0, mstatus
    li      t4, (1 << 20) | (1 << 21)   # TVM | TW
    or      t0, t0, t4
    csrw    mstatus, t0
    la      t1, s2_entry
    csrw    mepc, t1
    mret

h_bad:
    li      t3, SIG_BASE
    sw      t0, 0x24(t3)                # 非预期 mcause
    sw      t1, 0x28(t3)                # 非预期 mepc
    ori     s4, s4, 1                   # bit0
    li      t1, TOHOST
    li      t2, 0xC0DEF001
    sd      t2, 0(t1)
hspin:
    j       hspin

# ---------------------------------------------------------------------------
# hart1：M 态写方（一致性伙伴）
# ---------------------------------------------------------------------------
helper_h1:
    li      s3, XVAR
    li      t1, SYN
h1_wait:
    ld      t2, 8(t1)                   # 等 S 态的第一笔读完成
    beqz    t2, h1_wait
    li      t0, VX
    sd      t0, 0(s3)
    fence   rw, rw
    li      t2, 1
    sd      t2, 0(t1)                   # DATA_RDY
h1spin:
    j       h1spin
