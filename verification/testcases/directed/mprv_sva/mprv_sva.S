# =============================================================================
# mprv_sva.S — MPRV 的「S 态 VA 翻译」语义（M 态执行，MPRV=1 & MPP=S）
#
# 手册依据（Priv 1.12 §3.1.6.1 / R3S1 §5.3.1）：mstatus.MPRV=1 且当前在 M 态时，
#   **load/store 的特权 = MPP**（本用例 MPP=S）⇒ 数据访问必须按 S 态做地址翻译
#   与权限检查（satp 生效、PMP 按 S 检查、SUM/MXR 口径按 S）；**取指恒用当前特权
#   M**，不翻译、不看 PMP。trap 入口**不改** MPRV；xRET 仅在目标特权 != M 时清 0。
#
# 场景（bare M 态启动，Sv39 页表建在 DRAM，代码始终在 PA 0x8000_xxxx —— 若取指
#   被误当成 S 态翻译，本用例会在第一条取指就 fault，等价于负向自检）：
#   VA 0x4000_0000 → PA 0x8000_9000（页 0，RWX，U=0，A|D）
#   VA 0x4000_1000 → PA 0x8000_A000（页 1，RWX，U=0，A|D）——与页 0 不同 PA，
#                    跨页 8 B 访问若能读对两半，就证明两半都走了翻译
#   VA 0x4000_2000 → PA 0x8000_B000（页 2，RWX|U）——S 态无权（SUM=0）⇒ 必须 page fault
#
# 检查项：
#   F-1 环境自检（普通 DRAM 读写、PMP 覆盖）
#   F-2 MPRV load：ld VA 0x4000_0000 == PA 0x8000_9000 的内容
#   F-3 MPRV store：sd 到 VA 0x4000_0008 落在 PA 0x8000_9008（清 MPRV 后回读）
#   F-4 跨 4 KiB 8 B load @VA 0x4000_0FFC：两半分别来自 PA 0x8000_9FFC / 0x8000_A000
#   F-5 页内非对齐 8 B load @VA 0x4000_0002 == PA 0x8000_9002 的字节
#   F-6 U 页负向：MPRV=1/MPP=S 访问 U=1 页 ⇒ mcause=13、mtval=VA、rd 不被改写
#   F-7 trap 入口不得清 MPRV（异常返回前读回 mstatus.MPRV == 1）
#
# 失败码（tohost = (1<<16) | ERR）：
#   ERR 1 = 环境自检失败        ERR 2 = MPRV load 未走翻译
#   ERR 3 = MPRV store 未走翻译 ERR 4 = 跨页 8 B 访问错
#   ERR 5 = 页内非对齐访问错    ERR 6 = U 页未 fault 或 cause != 13
#   ERR 7 = U 页 tval != VA     ERR 8 = faulting load 改了 rd
#   ERR 9 = trap 入口清了 MPRV  ERR 10 = trap 次数不是 1
#   ERR 11 = 非 canonical 数据 VA 的 trap 次数错  ERR 12 = 其 cause != 13
#   ERR 13 = 其 mtval != 64 位非 canonical VA   ERR 14 = 该 faulting load 改了 rd
#   ERR 15 = 跨页 store 的页 0 半未落到 PA    ERR 16 = 跨页 store 的页 1 半未落到 PA
#   ERR 17 = 页内非对齐 store 未落到 PA
#
# -march=rv64ima（不带 C）：故障指令固定 4 B，trap 返回按 mepc+4 前进。
# =============================================================================

    .section .text.init
    .globl _start

    .equ TOHOST,     0x80001000
    .equ SIG,        0x80002000
    .equ PG0_PA,     0x80009000
    .equ PG1_PA,     0x8000A000
    .equ PG2_PA,     0x8000B000
    .equ ROOT_PA,    0x8000C000
    .equ L1_PA,      0x8000D000
    .equ L0_PA,      0x8000E000
    .equ VA0,        0x40000000          # VPN2=1, VPN1=0, VPN0=0
    .equ VA2,        0x40002000          # VPN0=2（U=1 页）
    .equ PTE_V,      0x001
    .equ PTE_R,      0x002
    .equ PTE_W,      0x004
    .equ PTE_X,      0x008
    .equ PTE_U,      0x010
    .equ PTE_A,      0x040
    .equ PTE_D,      0x080
    .equ PTE_RWXAD,  (PTE_V|PTE_R|PTE_W|PTE_X|PTE_A|PTE_D)
    .equ MSTATUS_MPRV, 17
    .equ MSTATUS_MPP_S, (1 << 11)
    .equ CSR_MXSTATUS, 0x7C0

_start:
    li      s6, 0                         # trap 计数
    # ---- trap 向量 ---------------------------------------------------------
    la      t0, trap
    csrw    mtvec, t0

    # ---- PMP：NAPOT 64 KiB @ 0x8000_0000，RWX（S/U 可用）-------------------
    #   MPRV=1 & MPP=S 时数据访问按 S 检查 PMP；不配置则每次访问都 access fault。
    li      t0, 0x20001FFF
    csrw    pmpaddr0, t0
    li      t0, 0x1F
    csrw    pmpcfg0, t0

    # ---- mxstatus.MM = 1（允许跨 4 KiB 拆分；复位值也是 1，显式写一次）-----
    li      t0, (1 << 15)
    csrs    CSR_MXSTATUS, t0

    # ---- 环境自检：普通 DRAM 读写 -----------------------------------------
    li      s0, 0x80003000
    li      t0, 0x1122334455667788
    sd      t0, 0(s0)
    ld      t1, 0(s0)
    beq     t0, t1, 1f
    li      t1, (1 << 16) | 1
    j       fail
1:

    # ---- 清零页表页 -------------------------------------------------------
    li      s0, ROOT_PA
    li      t0, 0x8000F000                # 三张表都清（C000..EFFF）
2:  sd      zero, 0(s0)
    addi    s0, s0, 8
    blt     s0, t0, 2b

    # ---- 建表（4 KiB 页）--------------------------------------------------
    # root[1] = L1_PA（非叶：仅 V）
    li      s0, ROOT_PA
    li      t0, ((L1_PA >> 12) << 10) | PTE_V
    sd      t0, 8(s0)                     # entry[1] => VPN2=1
    # L1[0] = L0_PA
    li      s0, L1_PA
    li      t0, ((L0_PA >> 12) << 10) | PTE_V
    sd      t0, 0(s0)
    # L0[0] = PG0_PA, L0[1] = PG1_PA（S 可读写），L0[2] = PG2_PA（U 页）
    li      s0, L0_PA
    li      t0, ((PG0_PA >> 12) << 10) | PTE_RWXAD
    sd      t0, 0(s0)
    li      t0, ((PG1_PA >> 12) << 10) | PTE_RWXAD
    sd      t0, 8(s0)
    li      t0, ((PG2_PA >> 12) << 10) | PTE_RWXAD | PTE_U
    sd      t0, 16(s0)
    sfence.vma

    # ---- 预置数据（此刻 satp 未开，全是 PA）-------------------------------
    li      s0, PG0_PA
    li      t0, 0x1122334455667788
    sd      t0, 0(s0)                     # PA 0x8000_9000
    li      t0, 0x99AABBCCDDEEFF00
    sd      t0, 8(s0)                     # PA 0x8000_9008
    li      t0, 0x11223344
    li      t1, (PG0_PA + 0xFFC)
    sw      t0, 0(t1)                     # PA 0x8000_9FFC（页 0 末尾 4 B）
    li      s0, PG1_PA
    li      t0, 0x99AABBCC
    sw      t0, 0(s0)                     # PA 0x8000_A000（页 1 首 4 B）
    li      s0, PG2_PA
    li      t0, 0x5555666677778888
    sd      t0, 0(s0)                     # U 页内容（负向用例不得读到它）

    # ---- 开 Sv39 ----------------------------------------------------------
    li      t0, ROOT_PA
    srli    t0, t0, 12
    li      t1, (8 << 60)                 # MODE=Sv39
    or      t0, t0, t1
    csrw    satp, t0
    sfence.vma

    # ---- MPRV=1 & MPP=S（MPRV 位与 MPP 位一起写）--------------------------
    li      t0, (3 << 11)                 # 先清 MPP（复位值 11=M，csrs 不会清位）
    csrc    mstatus, t0
    li      t0, (1 << MSTATUS_MPRV) | MSTATUS_MPP_S
    csrs    mstatus, t0                   # MPRV=1, MPP=S
    csrr    s10, mstatus                  # 诊断：mstatus 读回（trace 可见）
    csrr    s11, satp                     # 诊断：satp 读回

    # =====================================================================
    # F-2 MPRV load：VA → PA 翻译
    # =====================================================================
    li      s1, VA0
    ld      s2, 0(s1)
    li      t0, 0x1122334455667788
    beq     s2, t0, 3f
    li      t1, (1 << 16) | 2
    j       fail
3:

    # =====================================================================
    # F-3 MPRV store：写在 S 态 VA 上，PA 上能看到
    # =====================================================================
    li      t0, 0xCCCCDDDDEEEEFFFF
    sd      t0, 8(s1)                     # VA 0x4000_0008 → PA 0x8000_9008
    li      t3, (1 << MSTATUS_MPRV)
    csrc    mstatus, t3                   # 关 MPRV（M 态数据访问变 PA 直通）
    li      s0, PG0_PA
    ld      t1, 8(s0)
    li      t2, 0xCCCCDDDDEEEEFFFF
    beq     t1, t2, 4f
    li      t1, (1 << 16) | 3
    j       fail
4:
    # 还原 PA 0x8000_9008 的原始图案（F-5 的期望值按原始内容算）
    li      t3, (1 << MSTATUS_MPRV)
    csrc    mstatus, t3
    li      t0, 0x99AABBCCDDEEFF00
    sd      t0, 8(s0)
    csrs    mstatus, t3                   # 恢复 MPRV

    # =====================================================================
    # F-4 跨 4 KiB 的 8 B load：0x4000_0FFC 跨页 0 → 页 1
    #     期望 0x99AABBCC_11223344（两半来自不同 PA）
    # =====================================================================
    li      s1, (VA0 + 0xFFC)
    ld      s2, 0(s1)
    li      t0, 0x99AABBCC11223344
    beq     s2, t0, 5f
    li      t1, (1 << 16) | 4
    j       fail
5:

    # =====================================================================
    # F-5 页内非对齐 8 B load：VA 0x4000_0002 → PA 0x8000_9002
    #     PA 页内容: [00]=88 77 66 55 44 33 22 11 [08]=00 FF EE DD CC BB AA 99
    #     读 offset 2 的 8 B = 0xFF00_1122_3344_5566
    # =====================================================================
    li      s1, (VA0 + 2)
    ld      s2, 0(s1)
    li      t0, 0xFF00112233445566
    beq     s2, t0, 6f
    li      t1, (1 << 16) | 5
    j       fail
6:

    # =====================================================================
    # F-6 U 页负向：S 态（MPRV 展开后）访问 U=1 页必须 page fault（13）
    #     rd 不得被改写（保持 0xDEADBEEF）
    # =====================================================================
    li      s3, 0xDEADBEEF                # 期望 rd 保持不变
    li      s4, VA2                       # 期望 tval
    li      s1, VA2
u_ld:
    ld      s3, 0(s1)                     # 必须陷入
    nop

    # ---- 返回后检查 --------------------------------------------------------
    li      t0, 1
    bne     s6, t0, trap_cnt_bad          # ERR 10：trap 次数
    li      t0, 13
    bne     s7, t0, cause_bad             # ERR 6：cause（s7 = mcause）
    bne     s8, s4, tval_bad              # ERR 7：mtval
    li      t0, 0xDEADBEEF
    bne     s3, t0, rd_bad                # ERR 8：故障 load 不得写 rd
    # ---- F-7：trap 入口不得清 MPRV ----------------------------------------
    csrr    t0, mstatus
    slli    t0, t0, 46                    # 左移把 bit17 放到 bit63
    bltz    t0, 7f                        # 负数 ⇒ bit17 = 1
    li      t1, (1 << 16) | 9
    j       fail
7:

    # =====================================================================
    # F-8 非 canonical 数据 VA（MPRV 下有效特权 = S）必须报 page fault 13
    #     判据：数据侧 canonical 使能取**有效特权**（MPRV ? MPP : prv），
    #     而不是当前特权 M。漏掉这一项时低 39 位会被当作合法 VA 翻译并读回数据。
    #     （trap 进 M 后 MPP=M ⇒ 先重新置 MPP=S。）
    # =====================================================================
    li      t3, (3 << 11)
    csrc    mstatus, t3                   # 清 MPP（陷阱后 MPP=M）
    li      t3, (1 << 11)
    csrs    mstatus, t3                   # MPP=S
    li      s3, 0xCAFEBABE                # 期望 rd 不变
    li      s4, 0x8000000040000000        # 非 canonical（bit63=1，bit38=0）
    li      s6, 0                         # 重新计 trap 数
    mv      s1, s4
nc_ld:
    ld      s3, 0(s1)                     # 必须陷入
    nop

    li      t0, 1
    bne     s6, t0, nc_cnt_bad            # ERR 11
    li      t0, 13
    bne     s7, t0, nc_cause_bad          # ERR 12
    bne     s8, s4, nc_tval_bad           # ERR 13
    li      t0, 0xCAFEBABE
    bne     s3, t0, nc_rd_bad             # ERR 14

    # =====================================================================
    # F-9 跨 4 KiB 的 8 B store（MPRV=1 & MPP=S，重新置 MPP）
    #     VA 0x4000_0FFC 的 8 B 拆成两笔：PA 0x8000_9FFC 与 0x8000_A000
    #     （两半必须各自翻译到不同 PA —— 这是 store 侧拆分走翻译的证据）
    # =====================================================================
    li      t3, (3 << 11)
    csrc    mstatus, t3
    li      t3, (1 << 11)
    csrs    mstatus, t3                   # MPP=S（MPRV 仍为 1）
    li      s1, (VA0 + 0xFFC)
    li      t0, 0x1122334455667788
    sd      t0, 0(s1)                     # 跨页 store
    li      t3, (1 << MSTATUS_MPRV)
    csrc    mstatus, t3                   # 关 MPRV 回读 PA
    li      s0, (PG0_PA + 0xFFC)
    lwu     t1, 0(s0)
    li      t2, 0x55667788
    beq     t1, t2, 8f
    li      t1, (1 << 16) | 15
    j       fail
8:
    li      s0, PG1_PA
    lwu     t1, 0(s0)
    li      t2, 0x11223344
    beq     t1, t2, 9f
    li      t1, (1 << 16) | 16
    j       fail
9:

    # =====================================================================
    # F-10 页内非对齐 8 B store：VA 0x4000_0002 → PA 0x8000_9002
    # =====================================================================
    li      t3, (1 << MSTATUS_MPRV)
    csrs    mstatus, t3                   # 重新开 MPRV
    li      s1, (VA0 + 2)
    li      t0, 0x0123456789ABCDEF
    sd      t0, 0(s1)
    li      t3, (1 << MSTATUS_MPRV)
    csrc    mstatus, t3
    li      s0, (PG0_PA + 2)
    ld      t1, 0(s0)
    li      t2, 0x0123456789ABCDEF
    beq     t1, t2, 10f
    li      t1, (1 << 16) | 17
    j       fail
10:

    # =====================================================================
    # PASS
    # =====================================================================
    li      t3, (1 << MSTATUS_MPRV)
    csrc    mstatus, t3                   # tohost 走 M 态直通
    csrw    satp, zero                    # 关翻译（防干扰）
    sfence.vma
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
pass_spin:
    j       pass_spin

# ---- 失败路径 -------------------------------------------------------------
cause_bad:
    li      t1, (1 << 16) | 6
    j       fail
tval_bad:
    li      t1, (1 << 16) | 7
    j       fail
rd_bad:
    li      t1, (1 << 16) | 8
    j       fail
trap_cnt_bad:
    li      t1, (1 << 16) | 10
    j       fail
nc_cnt_bad:
    li      t1, (1 << 16) | 11
    j       fail
nc_cause_bad:
    li      t1, (1 << 16) | 12
    j       fail
nc_tval_bad:
    li      t1, (1 << 16) | 13
    j       fail
nc_rd_bad:
    li      t1, (1 << 16) | 14
    j       fail
fail:
    li      t3, (1 << MSTATUS_MPRV)
    csrc    mstatus, t3
    csrw    satp, zero
    sfence.vma
    # 先把诊断写进 signature（此处 MPRV 已关、satp 已关 ⇒ PA 直通）
    li      t0, SIG
    sd      t1, 0(t0)                     # [0] 错误码
    sd      s2, 8(t0)                     # [1] 观察到的值
    sd      s1, 16(t0)                    # [2] 访问的 VA
    sd      s6, 24(t0)                    # [3] trap 次数
    sd      s7, 32(t0)                    # [4] mcause
    sd      s8, 40(t0)                    # [5] mtval
    csrr    t2, mstatus
    sd      t2, 48(t0)                    # [6] mstatus
    csrr    t2, satp
    sd      t2, 56(t0)                    # [7] satp
    li      t0, TOHOST
    sd      t1, 0(t0)
fail_spin:
    j       fail_spin

# ---- 简单 trap handler（只碰寄存器，不访问内存）--------------------------
    .align 2
trap:
    addi    s6, s6, 1                     # trap 计数
    csrr    s7, mcause
    csrr    s8, mtval
    csrr    t0, mepc
    addi    t0, t0, 4                     # 4 B 定长指令
    csrw    mepc, t0
    mret
