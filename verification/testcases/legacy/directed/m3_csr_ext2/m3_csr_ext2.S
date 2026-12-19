# =============================================================================
# m3_csr_ext2.S —— 扩展 CSR 配置面（GC-08）+ 平台 ID 只读 CSR（GC-09）+ MCPER.SPER
#
# 分三段（每段机制、RTL 位置与 waiver 见同目录 README.md）：
#
#   A. 扩展配置面 ~27 个地址逐地址「写 → 读回」，按**可写位掩码**比对：
#      每个地址写两个互补图案（0xA5A5…/0x5A5A…，覆盖两种极性），
#      expected = pattern & WMASK；掩码外位必须读 0（mccr2 的硬件只读镜像除外）。
#      WMASK 与 RTL 同源：openpif_csr.sv 的 MCCR2_WMASK / MCPER_SPER_BIT /
#      mzoneid[43:0] / mllcpid[2:0]；openpif_ecc_report.sv 的 MEICR/SBEPA 位域。
#      W0C（mcer/mcer2）、自清脉冲（mcor）、已删除（mrmr）、MRO（mrvbr）单独验证；
#      mcdata0/1 是 M-RO ⇒ 写单独验证 cause 2（I-111，不计入「写→读回」）。
#
#   B. MCPER.SPER 对**全部 cache 维护类指令**的逐条门控（A-169）：
#      S 态 + SPER=1 → 21 条全部执行成功（陷阱计数必须不变）；
#      S 态 + SPER=0 → 21 条全部投递 cause 2，mtval = 该指令编码。
#      （手册表 3.9 的 18 条 + l2cache.* 3 条 = RTL 的 21 条 cache 类全集；
#        18 条的逐条清单见 README §3。）
#      每条陷阱的 mtval 依次折进一个顺序敏感校验和，全部进 signature。
#
#   C. 平台 ID 只读 CSR（GC-09）：mvendorid=0x5B7、其余（marchid/mimpid/mcpuid/
#      mapbaddr/mapbaddr2/mhaltcause/mdbginfo/mpcfifo/mdbginfo2）= 0；
#      并对只读编码地址 mcpuid 做一次「写 → cause 2 + mtval」负例。
#
# 内存映射（verification/tb/harness/openpif_sim_main.cpp，RAM 1 MiB）：
#   0x8000_0000 程序入口 / 0x80002000 signature（16×8B）/ 0x80001000 tohost
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|code → FAIL（code 见 ERR_*）。
#
# @spec-ref 手册表 4.6（PDF p66–67，扩展 M 模式 CSR 地址表）
# @spec-ref 手册 §19.4.3.7 图 19.44 / 表 19.5（PDF p415，MCPER.SPER）
# @spec-ref 手册 §3.2 表 3.9（PDF p54，18 条 cache 指令）与 §20（PDF p419+ 指令定义）
# @spec-ref spec/design/assumptions.md A-169 / A-203 / A-217
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,    0x80002000
    .equ TOHOST,      0x80001000

    # ---- 失败码 ----
    .equ ERR_A_NONZERO_TRAP, 1      # A 段出现非预期陷阱
    .equ ERR_P1_TRAP,        2      # B 段 SPER=1 相出现陷阱（应全放行）
    .equ ERR_COUNT,          3      # 陷阱计数不符（B 段 21、总计 22）
    .equ ERR_CAUSE,          4      # mcause 不是 2
    .equ ERR_TVAL,           5      # 只读 CSR 写的 mtval 不符
    .equ ERR_C_SEG,          6      # 平台 ID 常量不符
    .equ ERR_TRAP,           7      # 未预期异常（非 cause 2 / 9）

    # ---- 可写位掩码（与 RTL 逐位同源，见文件头）----
    .equ WMASK_MCCR2,   0x1ce710001 # L2EN/TPRF/DLAT/TLAT/IPRF/PAE
    .equ WMASK_MEICR,   0xe0000003  # RAMID[31:29] | FATAL_INJ | INJ_EN
    .equ WMASK_MZONEID, 0x00000fffffffffff  # 44 位
    .equ WMASK_MLLCPID, 0x7                 # 3 位
    .equ WMASK_SBEPA,   0x000000ffffffffff  # PA_W = 40
    .equ WMASK_MCPER,   0x1                 # SPER = bit0

    # ---- 两个互补图案（每个 bit 的 0/1 极性都被覆盖）----
    .equ PAT_A, 0xa5a5a5a5a5a5a5a5
    .equ PAT_B, 0x5a5a5a5a5a5a5a5a

    # ---- cache 维护类编码（custom-0 = 0x0b，funct3 = 0）----
    #   无 rs1 的整表操作：整条 32 bit 固定（rd=rs1=0），bits31:20 = 操作号；
    #   带 rs1 的操作：bits31:20 = 操作号、bits19:15 = rs1、rd 固定 0。
    #   与 openpif_core_defs_pkg::openpif_xt_decode / ISS 的 xtEnt 三处同源。
    .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
    .endm
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm

    .equ C_DCACHE_CALL,   0x001
    .equ C_DCACHE_IALL,   0x002
    .equ C_DCACHE_CIALL,  0x003
    .equ C_L2CACHE_CALL,  0x015
    .equ C_L2CACHE_IALL,  0x016
    .equ C_L2CACHE_CIALL, 0x017
    .equ C_ICACHE_IALL,   0x010
    .equ C_ICACHE_IALLS,  0x011
    .equ C_DCACHE_CPA,    0x029
    .equ C_DCACHE_IPA,    0x02a
    .equ C_DCACHE_CIPA,   0x02b
    .equ C_DCACHE_CVA,    0x025
    .equ C_DCACHE_CIVA,   0x027
    .equ C_DCACHE_CPAL1,  0x028
    .equ C_DCACHE_CVAL1,  0x024
    .equ C_ICACHE_IVA,    0x030
    .equ C_ICACHE_IPA,    0x038
    .equ C_DCACHE_IVA,    0x026
    .equ C_DCACHE_CSW,    0x021
    .equ C_DCACHE_ISW,    0x022
    .equ C_DCACHE_CISW,   0x023

    # cache 类指令全集（顺序即校验和折叠顺序；最后一条 = dcache.cisw）。
    # rs1 取 s1（x9）：陷阱处理程序只用 t3–t6 与 s6–s11，不会踩 s1。
    .macro CMO_SEQ
    TH_CMO      C_DCACHE_CALL
    TH_CMO      C_DCACHE_IALL
    TH_CMO      C_DCACHE_CIALL
    TH_CMO      C_L2CACHE_CALL
    TH_CMO      C_L2CACHE_IALL
    TH_CMO      C_L2CACHE_CIALL
    TH_CMO      C_ICACHE_IALL
    TH_CMO      C_ICACHE_IALLS
    TH_CMO_RS1  C_DCACHE_CPA,    9
    TH_CMO_RS1  C_DCACHE_IPA,    9
    TH_CMO_RS1  C_DCACHE_CIPA,   9
    TH_CMO_RS1  C_DCACHE_CVA,    9
    TH_CMO_RS1  C_DCACHE_CIVA,   9
    TH_CMO_RS1  C_DCACHE_CPAL1,  9
    TH_CMO_RS1  C_DCACHE_CVAL1,  9
    TH_CMO_RS1  C_ICACHE_IVA,    9
    TH_CMO_RS1  C_ICACHE_IPA,    9
    TH_CMO_RS1  C_DCACHE_IVA,    9
    TH_CMO_RS1  C_DCACHE_CSW,    9
    TH_CMO_RS1  C_DCACHE_ISW,    9
    TH_CMO_RS1  C_DCACHE_CISW,   9
    .endm

    # ---- A 段校验：reg 与立即数不同 → 折进 xor/or 两个累加器 ----
    .macro CHK reg, imm
    li      x15, \imm
    xor     x15, \reg, x15
    xor     s2, s2, x15
    or      s4, s4, x15
    addi    s5, s5, 1
    .endm

    # ---- A 段：写图案 → 读回 → 按掩码比对 ----
    .macro RWCHK addr, pat, exp
    li      t0, \pat
    csrw    \addr, t0
    csrr    a0, \addr
    CHK     a0, \exp
    .endm

    # 寄存器比较版（用于期望值不方便写成立即数、或需要先按位掩码的场景）
    .macro CHKR ra, rb
    xor     x15, \ra, \rb
    xor     s2, s2, x15
    or      s4, s4, x15
    addi    s5, s5, 1
    .endm

    # ---- 只比对可写位：读回 & mask 与 pattern & mask 比 ----
    #   用于带「硬件只读镜像位」的寄存器（mccr2 的 RFE/ECCEN/TSETUP/DSETUP）。
    .macro RWMCHK addr, pat, mask
    li      t0, \mask
    li      t1, \pat
    and     t1, t1, t0
    csrw    \addr, t1
    csrr    a0, \addr
    and     a0, a0, t0
    CHKR    a0, t1
    .endm

    # ---- 只读 / 写忽略：断言读回常量 ----
    .macro ROCHK addr, exp
    csrr    a0, \addr
    CHK     a0, \exp
    .endm

    # ---- 进入 S 态（satp 保持 Bare ⇒ VA == PA）----
    .macro ENTER_S target
    la      t0, \target
    csrw    mepc, t0
    li      t1, 0x1800              # MPP[12:11] 清 0
    csrc    mstatus, t1
    li      t1, 0x800               # MPP = 01（S）
    csrs    mstatus, t1
    mret
    .endm

# =============================================================================
# M 态入口
# =============================================================================
_start:
    li      tp, SIG_BASE
    li      s11, 0                  # 踩到 cause 2 的次数
    li      s2, 0                   # A 段 xor 累加器
    li      s4, 0                   # A 段 or  累加器
    li      s5, 0                   # A 段检查计数
    li      s3, 0                   # 0 = SPER=1 相 / 1 = SPER=0 相
    li      s7, 0
    li      s6, 0
    li      s8, 0                   # SPER=0 相 mtval xor
    li      s9, 0                   # SPER=0 相 mtval 顺序校验和
    li      s10, 0                  # SPER=0 相 mcause or
    la      t0, m_handler
    csrw    mtvec, t0

    # =========================================================================
    # A.0 mcper 复位值（SPER=1）——必须在任何写之前取
    # =========================================================================
    csrr    a0, 0x7d9
    sd      a0, 80(tp)              # w10 = 1（复位值）

    # mccr2 复位值先存起来：A 段写图案会改 L2 配置，段末恢复，避免后续段
    # 跑在奇怪的分区/延迟设置上。
    csrr    s0, 0x7c3

    # =========================================================================
    # A.1 mcper（0x7D9）：只有 SPER(bit0) 可写，其余位读 0
    # =========================================================================
    RWCHK   0x7d9, PAT_A, WMASK_MCPER          # A: bit0=1 → 1
    RWCHK   0x7d9, PAT_B, 0                    # B: bit0=0 → 0

    # =========================================================================
    # A.2 mccr2（0x7C3）：只有 WMASK 位可写；RFE/ECCEN/TSETUP/DSETUP 是硬件
    #     只读镜像（读回非 0，见 waiver W-CSR-EXT-2），因此只比对 WMASK 位。
    # =========================================================================
    RWMCHK  0x7c3, PAT_A, 0x1ce710001
    RWMCHK  0x7c3, PAT_B, 0x1ce710001

    # =========================================================================
    # A.3 mhint（0x7C5）：全 64 位可写（含 L1D 预取/AMR 功能位）
    # =========================================================================
    RWCHK   0x7c5, PAT_A, PAT_A
    RWCHK   0x7c5, PAT_B, PAT_B
    csrw    0x7c5, zero             # 恢复复位值（全关）

    # =========================================================================
    # A.4 mcor（0x7C2）：操作位自清 + 单拍脉冲（I-119）——写 1 后读回恒 0、
    #     不存储写入值；写 0 也不改变读回（恒 0）。
    # =========================================================================
    ROCHK   0x7c2, 0                # 复位 0
    li      t0, PAT_A
    csrw    0x7c2, t0
    ROCHK   0x7c2, 0                # 写 1 后自清，读回 0
    li      t0, PAT_B
    csrw    0x7c2, t0
    ROCHK   0x7c2, 0                # 再写一组操作位仍读回 0
    csrw    0x7c2, zero             # 写 0 不产生残留脉冲/值
    ROCHK   0x7c2, 0

    # =========================================================================
    # A.5 mrmr（0x7C6）：R1S4+ 已删除 —— 读 0、写无效、不陷入
    # =========================================================================
    ROCHK   0x7c6, 0
    li      t0, PAT_A
    csrw    0x7c6, t0
    ROCHK   0x7c6, 0

    # =========================================================================
    # A.6 mrvbr（0x7C7）：MRO = 复位向量基址 0x8000_0000；写投递 cause 2
    #     （I-111 的地址级只读判据把 01 编码的 MRVBR 也纳入 E1 拦截；负例放 C 段）
    # =========================================================================
    ROCHK   0x7c7, 0x80000000

    # =========================================================================
    # A.7 mcer（0x7C8）/ mcer2（0x7C4）：软件只能「写 0 清除」错误字段，
    #     不存储写入值；无硬件错误时读 0。
    # =========================================================================
    li      t0, PAT_A               # PAT_A bit31 = 1 → 不触发清除
    csrw    0x7c8, t0
    ROCHK   0x7c8, 0
    csrw    0x7c8, zero             # bit31 = 0 → 清除
    ROCHK   0x7c8, 0
    # I-248：0x7C8 在本核同时是 sysmap **段 0**（tohost 4 KB Device 窗口）。
    # 上面的探针把段 0 的 base/size/attr 写坏 ⇒ 退出时写 tohost 会按 DRAM 的
    # cacheable 属性进 L1D、永远到不了 AXI（harness 只认 AXI 上的 tohost）。
    # 探针语义已取完，这里把段 0 复位值写回：base=0x80001（PA 0x8000_1000）、
    # size=0（4 KB）、attr=0x09D（IO/NC）。
    li      t0, 0x40000809d
    csrw    0x7c8, t0

    li      t0, PAT_A
    csrw    0x7c4, t0
    ROCHK   0x7c4, 0
    csrw    0x7c4, zero
    ROCHK   0x7c4, 0

    # =========================================================================
    # A.8 mcins / mcindex / mcdata0 / mcdata1（0x7D2–0x7D5）
    #     mcins/mcindex：全 64 位存储；
    #     mcdata0/1：手册 §19.4.3.3 **机器模式只读** ⇒ 读恒 0（无 Cache 访问
    #     引擎）；写非法负例放 C 段（A 段收尾必须零陷阱）。
    # =========================================================================
    RWCHK   0x7d2, PAT_A, PAT_A
    RWCHK   0x7d2, PAT_B, PAT_B
    RWCHK   0x7d3, PAT_A, PAT_A
    RWCHK   0x7d3, PAT_B, PAT_B
    ROCHK   0x7d4, 0
    ROCHK   0x7d5, 0

    # =========================================================================
    # A.9 meicr（0x7D6）/ meicr2（0x7D7）：RAMID[31:29] | FATAL_INJ | INJ_EN
    #     注：写图案后必须立刻清 0，否则 INJ_EN=1 会让后续访存触发注错。
    # =========================================================================
    RWCHK   0x7d6, PAT_A, 0xa0000001
    RWCHK   0x7d6, PAT_B, 0x40000002
    csrw    0x7d6, zero
    ROCHK   0x7d6, 0

    RWCHK   0x7d7, PAT_A, 0xa0000001
    RWCHK   0x7d7, PAT_B, 0x40000002
    csrw    0x7d7, zero
    ROCHK   0x7d7, 0

    # =========================================================================
    # A.10 mbeaddr（0x7D8）/ mllwp（0x7F7）：全 64 位存储
    # =========================================================================
    RWCHK   0x7d8, PAT_A, PAT_A
    RWCHK   0x7d8, PAT_B, PAT_B
    RWCHK   0x7f7, PAT_A, PAT_A
    RWCHK   0x7f7, PAT_B, PAT_B

    # =========================================================================
    # A.11 mzoneid（0x7F5）/ mllcpid（0x7F6）：44 / 3 位存储，高位读 0
    # =========================================================================
    RWCHK   0x7f5, PAT_A, 0x000005a5a5a5a5a5
    RWCHK   0x7f5, PAT_B, 0x00000a5a5a5a5a5a
    RWCHK   0x7f6, PAT_A, 0x5
    RWCHK   0x7f6, PAT_B, 0x2

    # =========================================================================
    # A.12 msbepa（0x7FB）/ msbepa2（0x7FC）：存物理地址，PA_W = 40 位
    # =========================================================================
    RWCHK   0x7fb, PAT_A, 0x000000a5a5a5a5a5
    RWCHK   0x7fb, PAT_B, 0x0000005a5a5a5a5a
    RWCHK   0x7fc, PAT_A, 0x000000a5a5a5a5a5
    RWCHK   0x7fc, PAT_B, 0x0000005a5a5a5a5a

    # =========================================================================
    # A 段收尾：恢复 mccr2 / mcper，断言 A 段零陷阱
    # =========================================================================
    csrw    0x7c3, s0
    li      t0, WMASK_MCPER
    csrw    0x7d9, t0               # SPER = 1（B 段第一相要用）
    bnez    s11, err_a_trap

    # =========================================================================
    # B 段：打开厂商扩展门控（mxstatus.CUSTISAEE = bit22，A-31 位号推定）
    # =========================================================================
    li      t0, 0x400000
    csrs    0x7c0, t0               # mxstatus.CUSTISAEE = bit22

    # PMP：单条 TOR 覆盖 [0, 2^38)，否则 PMP 全 OFF 时 S 态取指会被拒
    # （M 态绕过 PMP，所以 A 段不受影响）。RTL/ISS 同口径。
    li      t0, 0x3fffffffff
    csrw    pmpaddr0, t0
    li      t0, 0x0f                # TOR | R | W | X
    csrw    pmpcfg0, t0

    # 第一相：SPER = 1 → 21 条 cache 指令在 S 态全部放行
    li      s1, 0x80003000          # CMO 操作数（PA=VA，Bare）
    li      s3, 0
    ENTER_S s_phase1
back1:
    bnez    s11, err_p1_trap

    # 第二相：SPER = 0 → 21 条全部投递 cause 2
    csrw    0x7d9, zero             # SPER = 0（M 态写，S 态无权写）
    li      s3, 1
    ENTER_S s_phase2
back2:
    li      t0, 21
    bne     s11, t0, err_count
    sd      s11, 24(tp)             # w3  = 21（SPER=0 相陷阱数）
    sd      s9,  32(tp)             # w4  = mtval 顺序校验和
    sd      s8,  40(tp)             # w5  = mtval xor
    sd      s10, 48(tp)             # w6  = mcause or（= 2）
    sd      s7, 112(tp)             # w14 = 2
    sd      s6, 120(tp)             # w15 = 最后一条 cache 指令的 mtval
    li      s3, 0
    li      t0, WMASK_MCPER
    csrw    0x7d9, t0               # 恢复 SPER = 1

    # =========================================================================
    # C 段（GC-09）：平台 ID 只读 CSR 常量回读
    # =========================================================================
    ROCHK   0xfc0, 0                # mcpuid
    sd      a0, 56(tp)              # w7 = 0
    ROCHK   0xf11, 0x5b7            # mvendorid = 厂商 A JEDEC
    sd      a0, 64(tp)              # w8 = 0x5B7
    ROCHK   0xf12, 0                # marchid
    ROCHK   0xf13, 0                # mimpid
    ROCHK   0xfc1, 0                # mapbaddr
    ROCHK   0xfc3, 0                # mapbaddr2
    ROCHK   0xfe0, 0                # mhaltcause
    ROCHK   0xfe1, 0                # mdbginfo
    ROCHK   0xfe2, 0                # mpcfifo
    ROCHK   0xfe3, 0                # mdbginfo2
    sd      a0, 72(tp)              # w9 = 0（全部零常量）

    # 只读编码地址（[11:10] = 2'b11）的写必须投递非法指令
    li      t0, 0
    csrw    0xfc0, t0               # mcpuid 只读 → cause 2
    li      t1, 2
    bne     s7, t1, err_cause
    li      t1, 0xfc029073
    slli    t1, t1, 32
    srli    t1, t1, 32              # mtval = 零扩展的 32 位指令字
    bne     s6, t1, err_tval

    # 01 编码的只读地址：E1 按 CSR 地址拦截（I-111）
    csrw    0x7c7, t0               # mrvbr M-RO → cause 2
    li      t1, 2
    bne     s7, t1, err_cause
    li      t1, 0x7c729073
    bne     s6, t1, err_tval
    csrw    0x7d4, t0               # mcdata0 M-RO → cause 2
    li      t1, 2
    bne     s7, t1, err_cause
    li      t1, 0x7d429073
    bne     s6, t1, err_tval
    csrw    0x7d5, t0               # mcdata1 M-RO → cause 2
    li      t1, 2
    bne     s7, t1, err_cause
    li      t1, 0x7d529073
    bne     s6, t1, err_tval

    # =========================================================================
    # 收尾：计数断言 + signature
    # =========================================================================
    li      t1, 25
    bne     s11, t1, err_count
    sd      s2,  0(tp)              # w0 = A 段 xor 累加器（0 = 全对）
    sd      s4,  8(tp)              # w1 = A 段 or  累加器（0 = 全对）
    sd      s5, 16(tp)              # w2 = A 段检查计数
    sd      s11, 104(tp)            # w13 = 25（21 CMO + mcpuid + mrvbr + mcdata0/1 两次）
    csrr    a0, 0x7c2
    sd      a0, 88(tp)              # w11 = mcor（操作位自清：两次写后读回恒 0）
    csrr    a0, 0x7d2
    sd      a0, 96(tp)              # w12 = mcins（PAT_B）

    li      t0, TOHOST
    sd      zero, 8(t0)
    ld      t2, 0(t0)
    li      t3, 32
8:  addi    t3, t3, -1
    bnez    t3, 8b
    li      t1, 1
    sd      t1, 0(t0)
5:  j       5b

# =============================================================================
# 错误出口：tohost = (1<<16) | code
# =============================================================================
    .balign 4
err_a_trap: li a0, ERR_A_NONZERO_TRAP
    j   err_exit
err_p1_trap: li a0, ERR_P1_TRAP
    j   err_exit
err_count:  li a0, ERR_COUNT
    j   err_exit
err_cause:  li a0, ERR_CAUSE
    j   err_exit
err_tval:   li a0, ERR_TVAL
    j   err_exit
err_c_seg:  li a0, ERR_C_SEG
    j   err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
6:  j       6b

# =============================================================================
# M 态陷阱入口
#   - cause 2（非法指令）：计数 + 折进校验和（仅在 SPER=0 相），mepc += 4
#   - cause 9（S 态 ecall）：本用例用它「从 S 态回到 M 态」，MPP 置 M
#   - 其他：直接 FAIL
# 只使用 t3–t6，不踩 s1（cache 指令的 rs1 操作数）与 s2/s4/s5。
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t4, mtval
    csrr    t6, mepc
    li      t3, 9
    beq     t5, t3, h_ecall
    li      t3, 2
    bne     t5, t3, h_bad
    mv      s7, t5
    mv      s6, t4
    addi    s11, s11, 1
    beqz    s3, 1f                  # SPER=1 相：不折叠（出现即由计数断言抓）
    slli    t3, s9, 5
    srli    t4, s9, 59
    or      t3, t3, t4
    csrr    t4, mtval
    xor     t3, t3, t4
    mv      s9, t3                  # 顺序敏感：h = ror5(h) ^ mtval
    xor     s8, s8, t4
    or      s10, s10, t5            # 全部 cause 的 OR
1:  csrr    t6, mepc
    addi    t6, t6, 4
    csrw    mepc, t6
    mret

h_ecall:
    beqz    s3, 2f
    la      t6, back2
    j       3f
2:  la      t6, back1
3:  csrw    mepc, t6
    li      t3, 0x1800              # MPP = 3（M）
    csrs    mstatus, t3
    mret

h_bad:
    li      a0, ERR_TRAP
    j       err_exit

# =============================================================================
# S 态：两相各跑一遍 cache 类全集，末尾 ecall 回 M（Bare，无页表）
# =============================================================================
    .balign 4
s_phase1:
    CMO_SEQ
    ecall

    .balign 4
s_phase2:
    CMO_SEQ
    ecall
