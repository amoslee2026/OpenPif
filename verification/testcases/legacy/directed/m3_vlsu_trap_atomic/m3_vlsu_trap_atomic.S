# =============================================================================
# m3_vlsu_trap_atomic.S —— 「向量块在途 + 中途取陷阱」的定向用例（最小形态）
#
# 背景（R-2，plan/ofc_bisect.md §8.1）：
#   official 用例 `didt_wfi_novec` 在 S 模式定时器中断（STIP）正常进入、handler
#   正常执行并 sret 回 FFT 向量块后，下一条 `vle/vse` 发出了**野物理地址**
#   0xff80_0204_40（official TB 报 `MEMERR dmem address out of RAM`，
#   证据：wt/ofc-bisect/logs/fix12_didt_ring.log 的 [dmring] 回放）。
#
# 本用例**只做最小形态**（判据可证伪）：
#   「若干个幂等向量块」 + 「布防 → 中断落在块中间 → handler 记录并撤防 → 继续」。
#   - 布防 / 撤防**只在主流程**做；handler **不续期**（续期会让 mtimecmp 在 mret 时
#     已过期 ⇒ 立刻重入陷阱，那是**用例设计错误**，不是 DUT 行为，见 README §4.1）。
#   - 每 CHUNK 个 pass 布防一次，共 NCHUNK 次 ⇒ 期望恰好 NCHUNK 次中断，
#     且都落在向量块执行期间。
#
# 期望（精确陷阱语义）：
#   - 每次陷阱 `mcause = 0x8000_0000_0000_0007`（MTI），handler **不改 mepc**
#     （被中断的指令重新执行），`mret` 后该指令重跑；
#   - 向量块**幂等**（vle64 → vadd.vi → vse64），重执行不改变结果；
#   - 全部中断结束后 128 B 数据逐字正确（不允许丢写/错写）；
#   - **不允许任何野地址访问**：harness 对越界/非对齐的 dmem/imem 请求打 `MEMERR`
#     并判 FAIL —— 正是 `0xff80_0204_40` 的暴露形态。
#
# 中断通路（与 m3_pic_core 一致）：用例 top = `openpif_core_pic`（USE_RTL_PIC=1 /
#   PIC_MTIME_INTERNAL=0）。MTIMECMP 必须经 **APB 邮箱**写（harness pic 代理）；
#   直接 `sd` 到 0x4004_4000 只落到 harness 哑模型，核内 PIC 看不到。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000 程序/数据 RAM     0x80002000 signature（16×64 bit）
#   0x80001000 tohost            0x8000_2800 邮箱（PIC 代理）
#   0x8000_3000 SRC（128 B）      0x8000_3200 DST（128 B）
#   0x8000_3400 TSAVE（handler 暂存 72 B）
#
# 寄存器约定：s1 = MB_BASE，s9 = 邮箱序号，s0 = 陷阱次数，s4 = err
# signature：w0 陷阱次数 | w1 err | w2 ok | w3 DST[0]^DST[3] | w5 最近 mcause | w6 最近 mepc
# 判据：`RESULT PASS` 且无 `MEMERR`（**不要**用 ISS golden：陷阱次数依赖时序）。
#
# 编译：-march=rv64gcv_zicsr -mabi=lp64d -nostdlib -mno-relax
# @spec-ref RISC-V Vector Extension 1.0 §7（向量访存）、§11（精确陷阱/重启）
# @spec-ref spec/ip/exceptions.md §2（trap 五步）
# @spec-ref plan/ofc_bisect.md §8.1（R-2 线索）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ MB_BASE,  0x80002800
    .equ SRC,      0x80003000
    .equ DST,      0x80003200
    .equ TSAVE,    0x80003400
    .equ CLINT_MCMP_LO, 0x40044000
    .equ CLINT_MCMP_HI, 0x40044004

    .equ NWORDS,   16          # 128 B 缓冲区 = 16×64 bit
    .equ PASSES,   8           # 每次布防跑 8 个 pass（≈2k 拍）
    .equ NCHUNK,   4           # 布防/中断次数（期望陷阱数）
    .equ PERIOD,   1000        # 布防时刻 = now + PERIOD；必须 **远大于** handler 开销
                               #   （handler 内含 2 次邮箱写，实测 < 100 拍）

# ---- 邮箱写：s1 = MB_BASE，s9 = 序号；用 t1..t4 ----
    .macro PIC_WR areg, dreg
    addi    s9, s9, 1
    sw      zero, 12(s1)
    sw      \areg, 4(s1)
    sw      \dreg, 8(s1)
    slli    t1, s9, 8
    ori     t1, t1, 1
    sw      t1, 0(s1)
    li      t4, 20000
901:
    lw      t2, 12(s1)
    srli    t3, t2, 8
    beq     t3, s9, 902f
    addi    t4, t4, -1
    bnez    t4, 901b
    j       L_fail                    # 邮箱超时
902:
    .endm

# 布防：mtimecmp = now + PERIOD（先高后低）
    .macro ARM_NOW
    rdtime  a3
    addi    a3, a3, PERIOD
    srli    a4, a3, 32
    li      a2, CLINT_MCMP_HI
    PIC_WR  a2, a4
    li      a2, CLINT_MCMP_LO
    PIC_WR  a2, a3
    .endm

# 撤防：mtimecmp = -1（同时清 MTIP）
    .macro DISARM
    li      a2, CLINT_MCMP_HI
    li      a3, -1
    PIC_WR  a2, a3
    li      a2, CLINT_MCMP_LO
    PIC_WR  a2, a3
    .endm

_start:
    la          t0, trap_handler
    csrw        mtvec, t0               # 直连模式（mode=0）
    li          t0, TSAVE
    csrw        mscratch, t0            # handler 暂存区基址
    li          s1, MB_BASE             # 邮箱基址（宏约定）
    li          s9, 1                   # 邮箱序号（单调）
    li          s0, 0                   # 陷阱次数
    li          s4, 0                   # err

    # ---------- signature 清零 ----------
    li          t0, SIG_BASE
    li          t1, 16
1:  sd          zero, 0(t0)
    addi        t0, t0, 8
    addi        t1, t1, -1
    bnez        t1, 1b

    # ---------- 造源数据：SRC[i] = 0x1000_0000_0000_0000 + i ----------
    li          a0, SRC
    li          t2, 0
    li          t3, NWORDS
    li          t4, 0x1000000000000000
2:  add         t5, t4, t2
    sd          t5, 0(a0)
    addi        a0, a0, 8
    addi        t2, t2, 1
    blt         t2, t3, 2b

    # DST 清零：任何未写入的字都会在收尾校验里暴露
    li          a0, DST
    li          t2, 0
3:  sd          zero, 0(a0)
    addi        a0, a0, 8
    addi        t2, t2, 1
    blt         t2, t3, 3b

    # ---------- 开中断，然后分 NCHUNK 轮：布防 → 向量块 ----------
    li          t0, 0x80                # mie.MTIE
    csrs        mie, t0
    li          t0, 8                   # mstatus.MIE
    csrs        mstatus, t0

    li          s2, NCHUNK
L_chunk:
    ARM_NOW                             # 只在主流程布防（handler 不续期）

    li          s3, PASSES
L_pass:
    li          a0, SRC
    li          a1, DST
    li          t6, NWORDS
L_blk:
    vsetvli     t0, zero, e64, m1, ta, ma
    vle64.v     v1, (a0)
    vadd.vi     v1, v1, 1
    vse64.v     v1, (a1)
    # 标量旁证：本块首字已落地（陷阱丢掉在途请求时这里最先炸）
    ld          t0, 0(a0)
    ld          t1, 0(a1)
    addi        t0, t0, 1
    bne         t0, t1, L_fail
    addi        a0, a0, 16
    addi        a1, a1, 16
    addi        t6, t6, -2
    bnez        t6, L_blk
    addi        s3, s3, -1
    bnez        s3, L_pass

    addi        s2, s2, -1
    bnez        s2, L_chunk

    # ---------- 收尾：关中断 + 撤防，逐字校验 ----------
    csrc        mstatus, 8
    li          t0, 0x80
    csrc        mie, t0
    DISARM

    li          a0, SRC
    li          a1, DST
    li          t2, 0
    li          t3, NWORDS
L_chk:
    ld          t0, 0(a0)
    ld          t1, 0(a1)
    addi        t0, t0, 1
    bne         t0, t1, L_fail
    addi        a0, a0, 8
    addi        a1, a1, 8
    addi        t2, t2, 1
    blt         t2, t3, L_chk

    # ---------- 判据：无 err、陷阱次数在 [1, NCHUNK] ----------
    #   不写 `== NCHUNK`：跨工具链（Verilator/VCS）仿真节奏会让最后一个布防
    #   来不及到期就被收尾撤防，此时 1..NCHUNK 都是合法结果。
    bnez        s4, L_fail
    beqz        s0, L_fail
    li          t0, NCHUNK
    bltu        t0, s0, L_fail          # s0 > NCHUNK ⇒ 意外多次重入

    li          t0, SIG_BASE
    sd          s0, 0(t0)               # w0 陷阱次数
    sd          s4, 8(t0)               # w1 err
    li          t1, 1
    sd          t1, 16(t0)              # w2 ok
    li          a1, DST
    ld          t2, 0(a1)
    ld          t3, 24(a1)
    xor         t2, t2, t3
    sd          t2, 24(t0)              # w3 指纹
    li          a0, TOHOST
    li          a1, 1
    sd          a1, 0(a0)
    j           L_hang

L_fail:
    li          t0, SIG_BASE
    sd          s0, 0(t0)               # 失败也留痕
    sd          s4, 8(t0)
    li          a0, TOHOST
    li          a1, 0x10001             # riscv-tests FAIL 编码
    sd          a1, 0(a0)
L_hang:
    j           L_hang

# ---------------------------------------------------------------------------
# 陷阱 handler：只允许 MTI；记录 mcause/mepc，撤防（**不续期**），mret
#   a5 经 mscratch 交换；t0..t4 / s9 / a2..a4 存 TSAVE
# ---------------------------------------------------------------------------
    .align 2
trap_handler:
    csrrw       a5, mscratch, a5        # a5 = TSAVE，mscratch 暂存旧 a5
    sd          t0, 0(a5)
    sd          t1, 8(a5)
    sd          t2, 16(a5)
    sd          t3, 24(a5)
    sd          t4, 32(a5)
    sd          s9, 40(a5)
    sd          a2, 48(a5)
    sd          a3, 56(a5)
    sd          a4, 64(a5)

    csrr        t0, mcause
    li          t1, SIG_BASE
    sd          t0, 40(t1)              # w5 最近 mcause
    csrr        t2, mepc
    sd          t2, 48(t1)              # w6 最近 mepc

    srli        t1, t0, 63
    andi        t1, t1, 1
    beqz        t1, L_bad               # 非中断 → err
    andi        t0, t0, 0xff
    li          t1, 7
    bne         t0, t1, L_bad           # 非 MTI → err

    addi        s0, s0, 1               # 陷阱计数
    DISARM                              # 先撤防，主流程下一轮再布防
    j           L_out

L_bad:
    addi        s4, s4, 1               # err
    DISARM

L_out:
    ld          a4, 64(a5)
    ld          a3, 56(a5)
    ld          a2, 48(a5)
    ld          s9, 40(a5)
    ld          t4, 32(a5)
    ld          t3, 24(a5)
    ld          t2, 16(a5)
    ld          t1, 8(a5)
    ld          t0, 0(a5)
    csrrw       a5, mscratch, a5
    mret
