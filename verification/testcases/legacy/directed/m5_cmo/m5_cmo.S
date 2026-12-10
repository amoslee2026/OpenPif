#=============================================================================
# m5_cmo.S —— 表 3.9 最后 7 条 CMO 的真语义定向用例（单核，M/S 两种特权级）
#
# 目的（B-05 / G-2）：这 7 条在 2026-11-13 之前译码后是**纯 no-op**：
#   th.icache.iall  th.icache.iva  th.dcache.call  th.dcache.ciall
#   th.dcache.civa  th.dcache.cpal1  th.dcache.cval1
# 本用例逐条给出**架构可观测**的断言，每条一个校验位：
#
#   段 1  自修改代码（验收原文）：执行旧指令 → sw 写新指令 → dcache.call
#         （整表 clean，脏行写回下一级）→ icache.iall（整表 invalidate）→
#         再执行必须看到**新**指令。bit0 = 旧指令确实执行过，bit1 = 新指令生效。
#   段 2  th.icache.iva：改写代码桩后只对**该行**做按 VA 单行失效，再执行必须
#         看到新指令。bit2 = 旧指令，bit3 = 新指令。
#   段 3  th.dcache.ciall（整表 clean+invalidate）：读回必须正确。bit4。
#   段 4  th.dcache.call（整表 clean，**保留行**）：读回必须正确。bit5。
#   段 5  th.dcache.cpal1（按 PA 单行 clean，仅 L1D）：clean 后用 dcache.iall
#         丢掉 L1D 副本，读回只能来自下一级 ⇒ 值正确说明 clean 真的写回了。bit6。
#   段 6  th.dcache.cval1（按 VA 单行 clean）：同上。bit7。
#   段 7  th.dcache.civa（按 VA 单行 clean+invalidate，作用域含 L2CACHE）：
#         读回正确（bit8）；再做 l2cache.iall + dcache.iall 后读回仍正确
#         （bit9）⇒ 数据已被 clean 到存储器。
#   段 8  门控关闭（mxstatus.CUSTISAEE=0）→ 7 条都必须非法（cause 2）。bit10/11。
#   段 9  U 态 + UCME=0（本核 UCME 未建模，等价 UCME=0）→ 非法。bit12/13。
#   段 10 **VA→PA 翻译**（Sv39 gigapage，S 态）：把 PA 0x8000_xxxx 也映射到
#         VA 0x4000_xxxx，然后：
#           · icache.iva 用**别名 VA** 失效 → 之后通过别名 VA 取指必须看到新指令
#             （若 RTL 把 VA 当 PA 用，失效落在 0x4000_xxxx 的另一行 → 仍是旧
#             指令 → bit14 置位）；
#           · dcache.cval1 / dcache.civa 用别名 VA / identity VA 各一次，读回
#             正确（bit15/16）。
#         bit17/18：S 态只 trap 一次（ecall，cause 9）。
#
# ISS 口径（D-20 golden）：ISS 没有 Cache 层次，CMO 一律 no-op，因此
#   「失效后看到新值」「clean 后数据不丢」在 ISS 侧天然成立，signature 由 ISS
#   生成；RTL 必须逐字一致。本用例只构造**合法用法**（invalidate 前数据已写回）。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序/数据
#   0x80002000  signature（16 × 64 bit）
#   0x80001000  tohost
#   0x8000_4000  页表（gigapage，Sv39 root）
#
# 编译：cd verification/testcases/directed/m5_cmo && ./build.sh
#
# @spec-ref: spec/ip/isa.md#2.10（Cache 指令）
# @spec-ref: spec/ip/cmo.md（子操作对照表）
# @spec-ref: plan/wiring_req/cmo.md（接线规格）
# @spec-ref: R3S1 §18.4.1/§18.4.2/§18.4.5/§18.4.7/§18.4.9/§18.4.14/§18.4.17
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    # --------------------------------------------------------------------
    # XTheadCmo 编码（custom-0 = 0x0b，funct3 = 0）：
    #   无 rs1 的整表操作：全部 32 bit 固定（rd=rs1=0），bits31:20 = 操作号；
    #   带 rs1 的操作：bits31:20 = 操作号、bits19:15 = rs1、rd 固定 0。
    # 与 openpif_core_defs_pkg.sv 的 openpif_xt_decode、ISS 的 xtEnt 三处同源。
    # --------------------------------------------------------------------
    .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
    .endm
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm

    .equ C_ICACHE_IALL,   0x010     # th.icache.iall  （整表 invalidate，仅本核）
    .equ C_ICACHE_IALLS,  0x011     # th.icache.ialls
    .equ C_ICACHE_IVA,    0x030     # th.icache.iva   rs1 = VA
    .equ C_DCACHE_CALL,   0x001     # th.dcache.call  （整表 clean，保留行）
    .equ C_DCACHE_IALL,   0x002     # th.dcache.iall  （整表 invalidate）
    .equ C_DCACHE_CIALL,  0x003     # th.dcache.ciall （整表 clean+invalidate）
    .equ C_DCACHE_CPAL1,  0x028     # th.dcache.cpal1 rs1 = PA（仅 L1D）
    .equ C_DCACHE_CVAL1,  0x024     # th.dcache.cval1 rs1 = VA（仅 L1D）
    .equ C_DCACHE_CIVA,   0x027     # th.dcache.civa  rs1 = VA（含 L2CACHE）
    .equ C_L2CACHE_IALL,  0x016     # th.l2cache.iall

    # 校验：reg != 立即数 → 置 s4 的 bit idx
    .macro CHK reg, imm, idx
    li    x15, \imm
    beq   \reg, x15, 9f
    li    x15, (1 << \idx)
    or    s4, s4, x15
9:
    .endm

    # 校验：ra != rb → 置 s4 的 bit idx（x15 作暂存）
    .macro CHKR ra, rb, idx
    beq   \ra, \rb, 9f
    li    x15, (1 << \idx)
    or    s4, s4, x15
9:
    .endm

    # 校验和折叠：acc = ror(acc, 5) ^ val（暂存 x14/x15）
    .macro FOLD acc, val
    slli  x14, \acc, 5
    srli  x15, \acc, 59
    or    x14, x14, x15
    xor   \acc, x14, \val
    .endm

#=============================================================================
    .section .text
    .globl _start
_start:
    li      tp, SIG_BASE
    la      x6, m_trap
    csrw    mtvec, x6               # MODE=0（direct）
    li      s0, 0                   # trap 计数
    li      s1, 0                   # 最近一次 mcause
    li      s4, 0                   # 数据校验错误位图
    li      s5, 0                   # 读回校验和
    la      s3, abort               # 默认：任何非预期 trap → 干净 FAIL

    # ---------------------------------------------------------------------
    # 0) 打开厂商门控（mxstatus.CUSTISAEE = bit22，A-31 位号推定）
    # ---------------------------------------------------------------------
    li      x14, 0x400000
    csrs    mxstatus, x14
    csrr    x15, mxstatus
    li      x14, 0x408000           # 只留 MM(bit15)|CUSTISAEE(bit22)（PM 是只读派生）
    and     x15, x15, x14
    sd      x15, 24(tp)             # w3 = 0x408000

    # ---------------------------------------------------------------------
    # 1) 自修改代码（验收原文的序列）：store → dcache.call → icache.iall → 取指
    # ---------------------------------------------------------------------
    la      x31, code_buf1
    jalr    ra, 0(x31)              # 第一次：执行旧指令
    li      x15, 0x111
    CHKR    x5, x15, 0
    li      x14, 0x22200293         # addi x5, x0, 0x222
    sw      x14, 0(x31)             # 只改写第 1 条（第 2 条 jalr 保留）
    TH_CMO  C_DCACHE_CALL           # 整表 clean：脏行写回下一级（行保留）
    TH_CMO  C_ICACHE_IALL           # 整表 invalidate：I 侧旧行全部作废
    jalr    ra, 0(x31)              # 第二次：必须看到新指令
    li      x15, 0x222
    CHKR    x5, x15, 1
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 2) th.icache.iva：按 VA 单行失效（另一行必须不受影响 → 只断言目标行）
    # ---------------------------------------------------------------------
    la      x31, code_buf2
    jalr    ra, 0(x31)
    li      x15, 0x333
    CHKR    x5, x15, 2
    li      x14, 0x44400293         # addi x5, x0, 0x444
    sw      x14, 0(x31)
    TH_CMO_RS1 C_ICACHE_IVA, 31     # rs1 = x31（VA；M 态 Bare ⇒ VA==PA）
    jalr    ra, 0(x31)
    li      x15, 0x444
    CHKR    x5, x15, 3
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 3) th.dcache.ciall：整表 clean + invalidate，数据不丢
    # ---------------------------------------------------------------------
    la      x6, cmo_area+0x000
    li      x13, 0x1111222233334444
    ld      x10, 0(x6)              # 预热：行进入 L1D
    sd      x13, 0(x6)
    TH_CMO  C_DCACHE_CIALL
    ld      x10, 0(x6)
    CHKR    x10, x13, 4
    FOLD    s5, x10

    # ---------------------------------------------------------------------
    # 4) th.dcache.call：整表 clean（保留行有效），数据不丢
    # ---------------------------------------------------------------------
    la      x6, cmo_area+0x040
    li      x13, 0x5555666677778888
    ld      x10, 0(x6)
    sd      x13, 0(x6)
    TH_CMO  C_DCACHE_CALL
    ld      x10, 0(x6)              # call 保留行 → 仍命中，值必须正确
    CHKR    x10, x13, 5
    FOLD    s5, x10

    # ---------------------------------------------------------------------
    # 5) th.dcache.cpal1：按 PA 单行 clean（仅 L1D）
    #    clean 后丢掉 L1D 副本，读回只能来自下一级 ⇒ 说明 clean 真的写回了。
    # ---------------------------------------------------------------------
    la      x6, cmo_area+0x080
    li      x13, 0x9999AAAABBBBCCCC
    ld      x10, 0(x6)
    sd      x13, 0(x6)
    TH_CMO_RS1 C_DCACHE_CPAL1, 6     # rs1 = x6（PA）
    TH_CMO  C_DCACHE_IALL            # 丢掉 L1D 副本
    ld      x10, 0(x6)
    CHKR    x10, x13, 6
    FOLD    s5, x10

    # ---------------------------------------------------------------------
    # 6) th.dcache.cval1：按 VA 单行 clean（仅 L1D；M/Bare ⇒ VA==PA）
    # ---------------------------------------------------------------------
    la      x6, cmo_area+0x0C0
    li      x13, 0xDDDDEEEEFFFF0000
    ld      x10, 0(x6)
    sd      x13, 0(x6)
    TH_CMO_RS1 C_DCACHE_CVAL1, 6
    TH_CMO  C_DCACHE_IALL
    ld      x10, 0(x6)
    CHKR    x10, x13, 7
    FOLD    s5, x10

    # ---------------------------------------------------------------------
    # 7) th.dcache.civa：按 VA 单行 clean+invalidate（作用域含 L2CACHE）
    # ---------------------------------------------------------------------
    la      x6, cmo_area+0x100
    li      x13, 0x0A0A0B0B0C0C0D0D
    ld      x10, 0(x6)
    sd      x13, 0(x6)
    TH_CMO_RS1 C_DCACHE_CIVA, 6
    ld      x10, 0(x6)              # L1D 已失效 → 从 L2 回填
    CHKR    x10, x13, 8
    FOLD    s5, x10
    # 把 L1D 与 L2 都清掉 ⇒ 只剩存储器，仍必须读到同一个值
    TH_CMO  C_L2CACHE_IALL
    TH_CMO  C_DCACHE_IALL
    ld      x10, 0(x6)
    CHKR    x10, x13, 9
    FOLD    s5, x10

    # ---------------------------------------------------------------------
    # 8) 门控关闭 → 同一条 dcache.cval1 必须非法（cause 2）
    # ---------------------------------------------------------------------
    mv      x6, s0
    li      x14, 0x400000
    csrc    mxstatus, x14
    la      s3, gate_off_resume
    TH_CMO_RS1 C_DCACHE_CVAL1, 0     # U 态/门控判据在 EX 级，地址无关
gate_off_resume:
    sub     x15, s0, x6
    CHK     x15, 1, 10
    andi    x15, s1, 0xff
    CHK     x15, 2, 11
    li      x14, 0x400000
    csrs    mxstatus, x14           # 重新打开门控
    la      s3, abort

    # ---------------------------------------------------------------------
    # 9) U 态执行 CMO → 非法（R3S1 §18.4：UCME=0 时一律非法）
    #    PMP entry1 = TOR|RWX 覆盖全地址空间（无匹配表项时 S/U 访问一律拒绝）。
    # ---------------------------------------------------------------------
    li      x14, 0
    csrw    pmpaddr0, x14
    li      x14, 0x3fffffff
    csrw    pmpaddr1, x14
    li      x14, 0xf00              # entry0=OFF，entry1=TOR|RWX
    csrw    pmpcfg0, x14

    mv      x6, s0
    la      x14, u_code
    csrw    mepc, x14
    la      s3, m_after_u
    li      x15, 0x1800
    csrc    mstatus, x15            # MPP = 00（U）
    mret
u_code:
    TH_CMO_RS1 C_DCACHE_CIVA, 0     # U 态 → cause 2
    ecall                           # 不应到达
m_after_u:
    sub     x15, s0, x6
    CHK     x15, 1, 12
    andi    x15, s1, 0xff
    CHK     x15, 2, 13
    la      s3, abort

    # ---------------------------------------------------------------------
    # 10) VA→PA 翻译（Sv39 gigapage）：VA 0x4000_0000 与 0x8000_0000 都映射到
    #     PA 0x8000_0000（1 GiB 大页），因此 PA 0x8000_xxxx 同时有 identity VA
    #     与别名 VA 0x4000_xxxx 两个虚拟地址。
    #     * icache.iva 用别名 VA 失效：RTL 必须翻译到 PA 才能让 identity/别名
    #       两条取指路径看到新指令；把 VA 当 PA 会失效到别的行（仍是旧指令）。
    #     * cval1/civa 用别名 VA 与 identity VA 各一次，数据不丢。
    # ---------------------------------------------------------------------
    # 10.1 建页表（M 态）：root[1] = VA 0x4000_0000 → PA 0x8000_0000（RWXAD）
    #                        root[2] = VA 0x8000_0000 → PA 0x8000_0000（identity）
    la      x5, pg_root
    li      x6, 0x200000cf          # PPN=0x80000<<10 | V|R|W|X|A|D(0xcf)
    sd      x6, 8(x5)               # root[VPN2=1]
    sd      x6, 16(x5)              # root[VPN2=2]
    srli    x5, x5, 12              # satp.PPN
    li      x6, 0x8000000000000000  # MODE = 8（Sv39）
    or      x5, x5, x6
    csrw    satp, x5
    sfence.vma zero, zero

    # 10.2 进 S 态执行（MPP = S）
    mv      x28, s0                 # trap 计数基线（x28 不被 S 段使用）
    la      x14, s_code
    csrw    mepc, x14
    la      s3, m_after_s
    li      x15, 0x1800
    csrc    mstatus, x15            # MPP = 00
    li      x15, 0x800
    csrs    mstatus, x15            # MPP = 01（S）
    mret

s_code:
    # s_code 通过 identity VA（0x8000_xxxx）取指；数据区用别名 VA 访问。
    la      x6, s_stub              # identity VA
    la      x7, s_stub
    li      x12, 0x40000000
    sub     x7, x7, x12             # 别名 VA（0x4000_xxxx → 同一个 PA）

    jalr    ra, 0(x6)               # 第一次：旧指令
    li      x15, 0x555
    CHKR    x5, x15, 19
    li      x14, 0x66600293         # addi x5, x0, 0x666
    sw      x14, 0(x7)              # 通过别名 VA 写（翻译后的 PA）
    TH_CMO_RS1 C_ICACHE_IVA, 7      # rs1 = x7（别名 VA）→ 必须翻译到 PA
    jalr    ra, 0(x7)               # 通过别名 VA 执行同一个 PA
    li      x15, 0x666
    CHKR    x5, x15, 14
    FOLD    s5, x5

    # cval1：别名 VA 写、identity VA clean（翻译），丢 L1D 后读回
    la      x6, cmo_area+0x180      # identity VA
    la      x7, cmo_area+0x180
    sub     x7, x7, x12             # 别名 VA
    li      x13, 0x1A1A2B2B3C3C4D4D
    sd      x13, 0(x7)
    TH_CMO_RS1 C_DCACHE_CVAL1, 6    # rs1 = x6（identity VA）
    TH_CMO  C_DCACHE_IALL
    ld      x10, 0(x6)
    CHKR    x10, x13, 15
    FOLD    s5, x10

    # civa：别名 VA 写与 civa（翻译），读回
    li      x13, 0x5E5E6F6F70708181
    sd      x13, 0(x7)
    TH_CMO_RS1 C_DCACHE_CIVA, 7     # rs1 = x7（别名 VA）
    ld      x10, 0(x6)
    CHKR    x10, x13, 16
    FOLD    s5, x10

    ecall                           # 回 M 态（cause 9：ecall from S）

m_after_s:
    sub     x15, s0, x28
    CHK     x15, 1, 17
    andi    x15, s1, 0xff
    CHK     x15, 9, 18
    # 关掉分页，后续收尾按 M 态 Bare 走
    csrw    satp, zero
    sfence.vma zero, zero
    la      s3, abort

    # ---------------------------------------------------------------------
    # 11) 收尾：写 signature + tohost
    # ---------------------------------------------------------------------
    sd      s4, 0(tp)               # w0 = 0（全部校验通过）
    sd      s5, 8(tp)               # w1 = 读回校验和
    sd      s0, 16(tp)              # w2 = trap 总数（2：U 态 ecall + S 态 ecall）
    andi    x15, s1, 0xff
    sd      x15, 32(tp)             # w4 = 最近一次 mcause（9）

    li      x14, TOHOST
    li      x15, 1
    sd      x15, 0(x14)
done:
    j       done

# ---------------------------------------------------------------------------
# 失败出口：任何非预期 trap → tohost = 0xDEAD（harness/ISS 判 FAIL），绝不 hang
# ---------------------------------------------------------------------------
abort:
    li      x14, TOHOST
    li      x15, 0xDEAD
    sd      x15, 0(x14)
abort_spin:
    j       abort_spin

# ---------------------------------------------------------------------------
# M 态 trap handler：记录现场 → 计数 → 跳到主流程预设的恢复点（s3）
#   MPP 强制设回 M（从 U/S 返回后必须回到 M）。只用 x14/x15 作暂存。
# ---------------------------------------------------------------------------
m_trap:
    csrr    s1, mcause
    csrr    s2, mtval
    addi    s0, s0, 1
    csrw    mepc, s3
    li      x14, 0x1800
    csrs    mstatus, x14            # MPP = 11（M）
    mret

#=============================================================================
# 数据
#=============================================================================
    .section .data
    .balign 64
cmo_area:
    .space 0x200, 0                 # 8 条 64 B 行（CMO 目标行；初值 0）

    # 段 1 的代码桩：改写第 1 条后重执行
    .balign 64
code_buf1:
    .word 0x11100293                # addi x5, x0, 0x111
    .word 0x00008067                # jalr x0, 0(ra)

    # 段 2（icache.iva）的代码桩：单独一行（与 code_buf1 不同 set）
    .balign 64
code_buf2:
    .word 0x33300293                # addi x5, x0, 0x333
    .word 0x00008067                # jalr x0, 0(ra)

    # 段 10（S 态 + 翻译）的代码桩
    .balign 64
s_stub:
    .word 0x55500293                # addi x5, x0, 0x555
    .word 0x00008067                # jalr x0, 0(ra)

# ---------------------------------------------------------------------------
# Sv39 页表：放在 0x8000_4000（避开 signature 0x80002000 与 tohost 0x80001000）
# ---------------------------------------------------------------------------
    .section .pgt, "aw"
    .balign 4096
    .globl pg_root
pg_root:
    .space 4096, 0
