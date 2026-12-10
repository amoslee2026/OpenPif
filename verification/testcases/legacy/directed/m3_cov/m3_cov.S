# =============================================================================
# m3_cov.S —— M3 覆盖率补洞定向用例（E-4：RTL line ≥ 85%）
#
# 目的：只用定向用例（不改 RTL）把上一轮基线未覆盖的语句块打掉。每一段都
# 对应一组明确的 RTL 行（详见同目录 README.md「覆盖点 → RTL 行」映射表）：
#
#   A. openpif_iu / openpif_core 译码+执行：
#      - W 型运算 addw/subw/sllw/srlw/sraw（ALU_ADDW 之外的四档 + OP-32 译码）
#      - OP-IMM：slti / xori；OP-IMM-32：addiw / slliw / srliw / sraiw
#      - 有符号/无符号比较：bge / bltu / bgeu（CMP_GE/LTU/GEU）
#      - 各宽度访存：lb/lh/lw/lbu/lhu/lwu + sb/sh/sw/sd
#      - 7 条非法编码（LOAD funct3=111、STORE funct3=100、
#        BRANCH funct3=010、OP-IMM-32 保留 funct7 ×2、SYSTEM funct3=100、
#        custom-0 未知编码）。注意 M 扩展编码（mul/mulw）在本 ISS 里
#        是合法的、RTL 却判非法（M1 不支持 M），属已知分歧，故不拿来做定向。
#      - 2026-11-26：原清单里的 FLD/FSD 已移出（D 扩展已实现，见 A3 段注释）。
#
#   B. openpif_l1d：
#      - f_sz_mask 的 size=0/1/2 档：PBMT=NC 页上的 lb/lh/lw 旁路请求
#      - 同 set（PA[13:6]=0x80）4 个不同 tag → 强制替换（evict 读端口仲裁）
#      - 说明：走查的 PMP 拒绝（f_af_cause）与 PTW 的 PMA Device 段两档
#        在本轮 RTL 上不可用（见 README §4 的缺陷 1/6），故不纳入。
#
#   C. openpif_mmu：
#      - f_pf_cause 的 WRITE 档（store 页错误 15）与 f_af_cause 的 LOAD/WRITE 档
#      - 保留组合 W=1/R=0、level0 非叶、NAPOT 非法组合、PBMT=3（保留）、
#        S 态访问 U 页（SUM=0/1）
#      - A/D 由**软件**管理（Svade，as-built）：A=0 的 load → cause 13，
#        A=1/D=0 的 store → cause 15；软件置位 + sfence 后重试成功。
#        （ADUE=1 的硬件置位通路未实现：ptw.sv:231 + core_top.sv:4381-4384）
#      - level1 叶（2MB 超页）的 f_vpn_mask/f_psz_out 档
#
#   D. openpif_csr：mseccfg / mhcr / mcycle / minstret / sie（读+写）/ sscratch /
#      mscratch / mcause / scause / mtval / stval / fcsr / pmpcfg2
#
#   E. openpif_fpu：fsgnj/fsgnjn/fsgnjx + fmin/fmax 的 NaN/零/相等/大小各分支
#
#   F. openpif_core_ifu_l1i：M 态 Bare 下取指到 PMA Device 段（comb 响应 + PMA
#      → CAUSE_FETCH_AF）
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000 程序/数据 RAM（1 MiB）、0x80002000 signature、0x80001000 tohost
#   0x8000_3000 数据页、0x8000_4000 各宽度访存页、0x8000_5000 NC 数据页
#   0x8000_6000/0x8000_E000/0x8001_6000/0x8001_E000  同 set（0x80）4 个 tag
#   0x8000_9000 根页表、0x8000_A000 一级页表、0x8000_B000 零级页表、
#   0x8000_D000 零级页表（level0 非叶测试）
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|err → FAIL（err 见 ERR_*）。
#
# @spec-ref 设计计划文档 coverage（未随仓分发） §4（未覆盖行分布）、§5（E-4 判据）
# @spec-ref spec/design/mas_memory.md §3/§4/§5（MMU/PMP、L1I/L1D）
# @spec-ref spec/ip/exceptions.md §1.3（cause 编码）、§2.5（mtval）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,    0x80002000
    .equ TOHOST,      0x80001000
    .equ ROOT_PT,     0x80009000
    .equ L1_PT,       0x8000A000
    .equ L0_PT,       0x8000B000
    .equ DATA_PA,     0x80003000
    .equ WSZ_PA,      0x80004000
    .equ NC_PA,       0x80005000
    .equ SET_A,       0x80006000
    .equ SET_B,       0x8000E000
    .equ SET_C,       0x80016000
    .equ SET_D,       0x8001E000
    .equ VA_NC,       0x40001000          # 零级 index1：4KB 叶，PBMT=1（NC）
    .equ VA_AD,       0x40002000          # 零级 index2：4KB 叶，无 A/D（硬件置位）
    .equ VA_RES,      0x40003000          # 零级 index3：W=1/R=0 保留组合
    .equ VA_NL,       0x40004000          # 零级 index4：叶仍是非叶（level0）→ PF
    .equ VA_NAP,      0x40005000          # 零级 index5：NAPOT 非法组合
    .equ VA_PB3,      0x40006000          # 零级 index6：PBMT=3 保留编码
    .equ VA_U,        0x40007000          # 零级 index7：U=1 页（S 需 SUM）
    .equ VA_UNMAP,    0x40008000          # 零级 index8：V=0（未映射，store PF）
    .equ VA_UNMAP2,   0x40009000          # 零级 index9：V=0（未映射，取指 PF）
    .equ VA_2M,       0x41000000          # 一级 index8：2MB 超页 → PA 0x8000_0000
    .equ DEV_FETCH,   0x0B000020          # PMA 段 4（Device）：M 态取指 → fetch AF

    .equ ERR_ILLEGAL,   1
    .equ ERR_PF_RES,    2
    .equ ERR_PF_NL,     3
    .equ ERR_PF_NAP,    4
    .equ ERR_PF_PB3,    5
    .equ ERR_PF_U,      6
    .equ ERR_PF_ST,     7
    .equ ERR_PF_FETCH,  8
    .equ ERR_DEV_FETCH, 9
    .equ ERR_AD,       10
    .equ ERR_2M,       11


# =============================================================================
# M 态启动
# =============================================================================
_start:
    li      tp, SIG_BASE
    li      s6, 0
    li      s7, 0
    li      s11, 0

    # ---- 陷阱向量（直接模式）----
    la      t0, m_handler
    csrw    mtvec, t0
    la      t0, s_handler
    csrw    stvec, t0

    # ---- PMP：entry1 = TOR [0, 4GiB) RWX（S/U 放行）；entry2 = NAPOT|RWX
    #      （走通 openpif_pmp 的 NAPOT 解码分支；最低号命中优先级由 entry1 的 TOR
    #      兜住，权限不受影响）。entry3 也配 NA4 意图覆盖 NA4 分支，但 CSR 的
    #      WARL 会把 A=2 归一成 OFF（NA4_EN=0），该分支实际不可达。----
    csrw    pmpaddr0, zero
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0x20000000
    csrw    pmpaddr2, t0
    li      t0, 0x20000000
    csrw    pmpaddr3, t0
    li      t0, 0x171f0f00            # e3=NA4|RWX, e2=NAPOT|RWX, e1=TOR|RWX, e0=OFF
    csrw    pmpcfg0, t0

    # ---- 页错误/访问错误委托到 S（M 态自身不受委托影响）----
    li      t0, (1<<1)|(1<<5)|(1<<7)|(1<<12)|(1<<13)|(1<<15)
    csrw    medeleg, t0

    # ---- menvcfg.PBMTE = 1（Svpbmt 生效前提）----
    li      t0, 1
    slli    t0, t0, 62
    csrs    menvcfg, t0

    # =========================================================================
    # A. 整型运算 / 译码覆盖（bare 模式）
    #    W 型运算 + OP-IMM/OP-IMM-32 的立即数档 + 三种比较分支
    # =========================================================================
    li      s0, 0x0000000080000001
    li      s1, 0x000000007fffffff
    addw    a0, s0, s1
    subw    a1, s0, s1
    sllw    a2, s0, s1
    srlw    a3, s0, s1
    sraw    a4, s0, s1
    addiw   a5, s0, -1
    slliw   a6, s0, 4
    srliw   a7, s0, 4
    sraiw   t2, s0, 4

    xor     s2, a0, a1
    xor     s2, s2, a2
    xor     s2, s2, a3
    xor     s2, s2, a4
    xor     s2, s2, a5
    xor     s2, s2, a6
    xor     s2, s2, a7
    xor     s2, s2, t2
    sd      s2, 0(tp)                 # w0

    # ---- slti / xori（OP-IMM 的 010 / 100 档）----
    slti    s3, s0, 5
    xori    s3, s3, 0x7ff
    sltiu   s4, s0, 5
    xor     s3, s3, s4
    # ---- bge / bltu / bgeu（CMP_GE / CMP_LTU / CMP_GEU）----
    li      s5, 1
    bge     s0, s1, 1f                # 0x8000_0001 > 0x7fff_ffff（有符号）→ 不跳
    ori     s5, s5, 0x10
1:  bltu    s0, s1, 2f                # 无符号：0x8000_0001 > 0x7fff_ffff → 不跳
    ori     s5, s5, 0x20
2:  bgeu    s0, s1, 3f                # 无符号 ≥ → 跳
    ori     s5, s5, 0x40
3:  sd      s5, 8(tp)                 # w1 = 0x31

    # =========================================================================
    # A2. 各宽度访存（lb/lh/lw/lbu/lhu/lwu + sb/sh/sw/sd）
    # =========================================================================
    li      s0, WSZ_PA
    li      t0, 0x1122334455667788
    sd      t0, 0(s0)
    lb      a0, 0(s0)
    lh      a1, 0(s0)
    lw      a2, 0(s0)
    lbu     a3, 0(s0)
    lhu     a4, 0(s0)
    lwu     a5, 0(s0)
    ld      a6, 0(s0)
    xor     s2, a0, a1
    xor     s2, s2, a2
    xor     s2, s2, a3
    xor     s2, s2, a4
    xor     s2, s2, a5
    xor     s2, s2, a6
    sb      s2, 0x10(s0)
    sh      s2, 0x12(s0)
    sw      s2, 0x14(s0)
    ld      t1, 0x10(s0)              # 读回：低 3 个半字被覆盖、高 2 字节仍是原值
    xor     s2, s2, t1
    sd      s2, 16(tp)                # w2

    # =========================================================================
    # B. D-cache 替换（同 set 4 个 tag → 2 路必有替换读）
    # =========================================================================
    li      s0, SET_A
    li      s1, SET_B
    li      s2, SET_C
    li      s3, SET_D
    li      t0, 0xaaaa000000000000
    sd      t0, 0(s0)
    li      t0, 0xbbbb000000000000
    sd      t0, 0(s1)
    li      t0, 0xcccc000000000000
    sd      t0, 0(s2)
    li      t0, 0xdddd000000000000
    sd      t0, 0(s3)
    li      a0, 0
    li      t2, 4
4:  ld      t3, 0(s0)
    ld      t4, 0(s1)
    ld      t5, 0(s2)
    ld      t6, 0(s3)
    xor     a0, a0, t3
    xor     a0, a0, t4
    xor     a0, a0, t5
    xor     a0, a0, t6
    addi    t2, t2, -1
    bnez    t2, 4b
    sd      a0, 24(tp)                # w3

    # =========================================================================
    # A3. 7 条非法编码（每条各触发一次 cause 2，handler 跳过）
    #   2026-11-26 更正：原清单把 FLD(0x3007)/FSD(0x3027) 当「本核无 D」的非法编码。
    #   D 扩展已实现（misa.bit3=1，见 rtl/common/openpif_params_pkg.sv:180；
    #   m2_fp_d 已 PASS），这两条现在是**合法**访存指令（rs1=x0 ⇒ 访问地址 0，
    #   会变成 cause 5/7 访问异常而不是 cause 2），故移出非法清单。
    # 注：原版这里有一条裸 `wfi`（只为覆盖「retire 后进入停等」），删除理由：
    #   `rtl/core/openpif_lpm.sv` 按手册实现 WFI 停等 + 关核时钟，唤醒只认已使能中断；
    #   单核 harness 无 timer ⇒ `mtip` 永不置起 ⇒ 永久停等（实测 --max-cycles 4M 仍超时）。
    #   WFI 停等/唤醒已由 m5_lpm 覆盖，本用例不再承担该覆盖点（A-216 同批记录）。
    # =========================================================================
    li      s11, 0
    .word   0x00007003                # LOAD  funct3=111（保留）→ illegal
    .word   0x00004023                # STORE funct3=100（保留）→ illegal
    .word   0x00002063                # BRANCH funct3=010（保留）→ illegal
    .word   0x4200501b                # OP-IMM-32 funct3=101 funct7=0100001 → illegal
    .word   0x00004073                # SYSTEM funct3=100（非 CSR）→ illegal
    .word   0x0000000b                # custom-0 未知编码 → illegal
    .word   0x2000501b                # OP-IMM-32 funct3=101 funct7=0010000 → illegal
    sd      s11, 32(tp)               # w4 = 7
    li      t0, 7
    bne     s11, t0, err_illegal
    li      t0, 2                     # 最后一条必须是 cause 2
    bne     s7, t0, err_illegal

    # =========================================================================
    # E. FPU：fsgnj/fsgnjn/fsgnjx + fmin/fmax 的 NaN/零/相等/大小分支
    # =========================================================================
    li      t0, 0x2000                # mstatus.FS = 01（否则浮点指令非法）
    csrs    mstatus, t0
    li      t0, 0x3f800000            # 1.0
    fmv.w.x f1, t0
    li      t0, 0x40000000            # 2.0
    fmv.w.x f2, t0
    li      t0, 0x7fc00000            # qNaN
    fmv.w.x f3, t0
    li      t0, 0x80000000            # -0.0
    fmv.w.x f4, t0
    li      t0, 0x00000000            # +0.0
    fmv.w.x f5, t0
    fsgnj.s  f6, f1, f4
    fsgnjn.s f7, f1, f4
    fsgnjx.s f8, f1, f4
    fmin.s  f9,  f1, f2               # 1,2 → 1
    fmin.s  f10, f2, f1               # 2,1 → 1
    fmin.s  f11, f3, f3               # NaN,NaN
    fmin.s  f12, f3, f1               # NaN,1
    fmin.s  f13, f1, f3               # 1,NaN
    fmin.s  f14, f4, f5               # -0,+0 → -0
    fmin.s  f15, f1, f1               # 相等
    fmax.s  f16, f1, f2               # 1,2 → 2
    fmax.s  f17, f2, f1               # 2,1 → 2
    fmax.s  f18, f4, f5               # -0,+0 → +0
    fmv.x.w a0, f6
    fmv.x.w a1, f7
    fmv.x.w a2, f8
    fmv.x.w a3, f9
    fmv.x.w a4, f10
    fmv.x.w a5, f11
    fmv.x.w a6, f12
    fmv.x.w a7, f13
    xor     s2, a0, a1
    xor     s2, s2, a2
    xor     s2, s2, a3
    xor     s2, s2, a4
    xor     s2, s2, a5
    xor     s2, s2, a6
    xor     s2, s2, a7
    fmv.x.w a0, f14
    fmv.x.w a1, f15
    fmv.x.w a2, f16
    fmv.x.w a3, f17
    fmv.x.w a4, f18
    xor     s2, s2, a0
    xor     s2, s2, a1
    xor     s2, s2, a2
    xor     s2, s2, a3
    xor     s2, s2, a4
    sd      s2, 40(tp)                # w5

    # =========================================================================
    # 建页表（M 态 bare，物理地址直写）
    # =========================================================================
    li      s0, ROOT_PT
    li      t0, (0x80000 << 10) | 0xcf        # root[2]：1GB 恒等叶（代码/数据/签名）
    sd      t0, 16(s0)
    li      t0, (0x8000a << 10) | 0x01        # root[1]：非叶 → 一级页表
    sd      t0, 8(s0)
    sd      zero, 0(s0)                       # root[0]：先置无效（PTW 段测试再改）

    # 一级页表：只有 index0（非叶 → 零级页表）与 index8（2MB 超页）
    li      s1, L1_PT
    li      t0, (0x8000b << 10) | 0x01        # L1[0]：非叶 → 零级页表 0x8000_B000
    sd      t0, 0(s1)
    li      t0, (0x80000 << 10) | 0xcf        # L1[8]：2MB 超页 → PA 0x8000_0000
    sd      t0, 64(s1)

    # 零级页表：4KB 叶窗口 VA_BASE+ (index << 12)
    li      s2, L0_PT
    li      t0, (0x80003 << 10) | 0xc7        # [0] 普通 4KB 叶 → PA 0x8000_3000
    sd      t0, 0(s2)
    li      t0, (0x80005 << 10) | 0xc7 | (1 << 61)   # [1] NC 叶 → 0x8000_5000
    sd      t0, 8(s2)
    li      t0, (0x80003 << 10) | 0x07        # [2] 无 A/D → 硬件置位
    sd      t0, 16(s2)
    li      t0, (0x80003 << 10) | 0x05        # [3] W=1/R=0（保留组合）
    sd      t0, 24(s2)
    li      t0, 0x01                          # [4] V=1 但无 R/X → level0 非叶
    sd      t0, 32(s2)
    li      t0, (0x80003 << 10) | 0x03 | (1 << 63)   # [5] N=1 且 ppn[3:0]!=8
    sd      t0, 40(s2)
    li      t0, (0x80005 << 10) | 0xc7 | (3 << 61)   # [6] PBMT=3（保留）
    sd      t0, 48(s2)
    li      t0, (0x80005 << 10) | 0xd7        # [7] U 页
    sd      t0, 56(s2)
    sd      zero, 64(s2)                      # [8] V=0（未映射）

    # ---- 数据页初值（经恒等映射写）----
    li      s0, DATA_PA
    li      t0, 0x1122334455667788
    sd      t0, 0(s0)
    # 注：NC_PA（C2/C8 的 PBMT=1 页）初值改在 S 态经 NC 别名写（见 C0）：
    # 写回式 D-cache 的 cacheable store 没有 clean 时不会落到存储器，而 NC 通路
    # 只看存储器，在这里写会让 C2/C8 读到 0。

    # ---- satp = Sv39 | 根表 PPN ----
    li      t0, 8
    slli    t0, t0, 60
    li      t1, (ROOT_PT >> 12)
    or      t0, t0, t1
    csrw    satp, t0

    # ---- 进入 S 态（显式设 MPP=S，不依赖复位值）----
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1000
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    li      t0, 0x80
    csrs    mstatus, t0
    mret

# =============================================================================
# S 态：分页边界 / 权限 / A-D / PTW 的 PMA 段
# =============================================================================
s_entry:
    sfence.vma zero, zero
    li      s5, 0                     # S 态陷阱计数

    # ---- C0：NC 页初值（MUST 经 NC 别名写，理由见 M 态初值处的注释）----
    li      s1, VA_NC
    li      t0, 0x0123456789abcdef
    sd      t0, 0(s1)

    # ---- C1：2MB 超页（level1 叶）读 → f_vpn_mask/f_psz_out 档 ----
    li      s0, VA_2M + 0x3000
    ld      a0, 0(s0)
    sd      a0, 48(tp)                # w6
    li      t0, 0x1122334455667788
    bne     a0, t0, err_2m

    # ---- C2：NC 页上 lb/lh/lw（L1D f_sz_mask 的 size=0/1/2 档）----
    li      s1, VA_NC
    lb      a0, 0(s1)
    lh      a1, 0(s1)
    lw      a2, 0(s1)
    lbu     a3, 5(s1)
    lhu     a4, 6(s1)
    lwu     a5, 0(s1)
    xor     a6, a0, a1
    xor     a6, a6, a2
    xor     a6, a6, a3
    xor     a6, a6, a4
    xor     a6, a6, a5
    sd      a6, 56(tp)                # w7

    # ---- C3：A/D 由**软件**管理（Svade；本 RTL 的 ADUE 路径未实现）----
    #   证据：rtl/mmu/openpif_ptw.sv:229-231 —— PTE 需要置 A/D 且
    #   `!menvcfg.ADUE` 时直接报 page fault；而 `menvcfg.ADUE=1` 的硬件置位
    #   通路在 core_top 有 SIM 断言直接挡住：
    #   rtl/core/openpif_core_top.sv:4381-4384「PTW A/D update needs a writable
    #   probe port (menvcfg.ADUE path unimplemented)」⇒ as-built 只有 Svade。
    #   2026-11-26 更正：旧版期望「硬件置 A/D」（MM_PMP_WR→AD_WR→AD_RD→MM_FILL），
    #   在 as-built 上第一条 ld 就吃 cause 13（实测 tohost=0xa0001=ERR_AD）。
    #   顺序很关键：**先**用 store 触发一次新的走查（D=0 → cause 15），
    #   再让 load 走（A=1,D=0 对 load 合法）—— DTLB 一旦有表项就不再查 D。
    li      s1, VA_AD
    li      s3, (L0_PT + 16)          # L0[2] 的 PTE 物理地址（恒等映射）
    ld      a0, 0(s1)                 # A=0 → load 页错误（cause 13）
    li      t0, 13
    bne     s7, t0, err_ad
    ld      a1, 0(s3)
    ori     a1, a1, 0x40              # 软件置 A
    sd      a1, 0(s3)
    sfence.vma zero, zero
    li      t0, 0xcafebabedeadbeef
    sd      t0, 8(s1)                 # A=1,D=0 的 store → 走查 → cause 15
    li      t0, 15
    bne     s7, t0, err_ad
    ld      a0, 0(s1)                 # load 不需要 D → 读到 DATA_PA 的 magic
    li      t0, 0x1122334455667788
    bne     a0, t0, err_ad
    ld      a1, 0(s3)
    ori     a1, a1, 0x80              # 软件置 D
    sd      a1, 0(s3)
    sfence.vma zero, zero
    li      t0, 0xcafebabedeadbeef
    sd      t0, 8(s1)                 # 重试 → 写成功
    ld      a2, 8(s1)
    bne     a2, t0, err_ad
    ld      a1, 0(s3)
    sd      a1, 64(tp)                # w8 = 软件更新后的 PTE（A|D=0xC0）
    andi    a2, a1, 0xc0
    li      t0, 0xc0
    bne     a2, t0, err_ad

    # ---- C4：保留组合（W=1、R=0）→ load 页错误 13 ----
    li      s0, VA_RES
    ld      a0, 0(s0)
    sd      s7, 72(tp)                # w9 = scause
    li      t0, 13
    bne     s7, t0, err_pf_res

    # ---- C5：level0 非叶 → 页错误 13 ----
    li      s0, VA_NL
    ld      a0, 0(s0)
    sd      s7, 80(tp)                # w10
    li      t0, 13
    bne     s7, t0, err_pf_nl

    # ---- C6：NAPOT 非法组合（level0 叶但 ppn[3:0] != 4'b1000）→ 页错误 13 ----
    li      s0, VA_NAP
    ld      a0, 0(s0)
    sd      s7, 88(tp)                # w11
    li      t0, 13
    bne     s7, t0, err_pf_nap

    # ---- C7：PBMT=3（保留）→ 页错误 13 ----
    li      s0, VA_PB3
    ld      a0, 0(s0)
    sd      s7, 96(tp)                # w12
    li      t0, 13
    bne     s7, t0, err_pf_pb3

    # ---- C8：S 态访问 U 页（SUM=0 → 13；SUM=1 → 成功）----
    li      s0, VA_U
    ld      a0, 0(s0)
    sd      s7, 104(tp)               # w13
    li      t0, 13
    bne     s7, t0, err_pf_u
    li      t0, (1 << 18)             # sstatus.SUM = 1（S 态不能碰 mstatus）
    csrs    sstatus, t0
    ld      a1, 0(s0)
    sd      a1, 112(tp)               # w14 = NC_PA 的内容
    li      t0, (1 << 18)
    csrc    sstatus, t0
    li      t0, 0x0123456789abcdef
    bne     a1, t0, err_pf_u

    # ---- C9：store 页错误（cause 15 → f_pf_cause 的 WRITE 档）----
    li      s0, VA_UNMAP
    sd      zero, 0(s0)
    li      t0, 15
    bne     s7, t0, err_pf_st
    mv      s8, s7                    # 记下 store PF cause

    # ---- C10：取指页错误（cause 12）----
    la      s10, s_pf_resume
    li      s0, VA_UNMAP2
    jalr    zero, 0(s0)
s_pf_resume:
    li      t0, 12
    bne     s7, t0, err_pf_fetch
    mv      s9, s7                    # 记下 fetch PF cause

    # ---- w15 = (fetch PF cause << 8) | (store PF cause) ----
    slli    a0, s9, 8
    or      a0, a0, s8
    sd      a0, 120(tp)               # w15

    # ---- 回到 M 态（S 态 ecall，cause 9 未委托）----
    ecall

# =============================================================================
# M 态：Device 取指 + csr 覆盖 + 收尾
# =============================================================================
m_cont:
    # ---- F：M 态 Bare 取指到 Device 段 → fetch access fault（cause 1）----
    la      s10, dev_fetch_resume
    li      s0, DEV_FETCH
    jalr    zero, 0(s0)
dev_fetch_resume:
    li      t0, 1
    bne     s7, t0, err_dev_fetch

    # ---- D：CSR 读/写覆盖 ----
    # 先写 0 再读：读回值在 RTL 与 ISS 两边都确定（mcycle/minstret 是自由计数
    # 器，两边时序不同，**不能**读 —— 会让 lockstep 的 wdata 比对分歧）。
    csrr    t0, 0x3a2                 # pmpcfg2：读（两边复位值都是 0）
    csrw    0x3a2, t0
    csrw    0x7c1, zero               # mhcr（DE/IE 在 core 里硬接，写 0 不影响通路）
    csrr    t0, 0x7c1
    csrw    0x747, zero               # mseccfg（MMWP/MML/RLB 保持 0）
    csrr    t0, 0x747
    csrw    0x104, zero               # sie
    csrr    t0, 0x104
    csrw    0x140, zero               # sscratch
    csrr    t0, 0x140
    csrw    0x340, zero               # mscratch
    csrr    t0, 0x340
    csrw    0x142, zero               # scause
    csrr    t0, 0x142
    csrw    0x143, zero               # stval
    csrr    t0, 0x143
    csrw    0x342, zero               # mcause
    csrr    t0, 0x342
    csrw    0x343, zero               # mtval
    csrr    t0, 0x343
    csrw    0x003, zero               # fcsr（顺带清 fflags）
    csrr    t0, 0x003

    # ---- 回写 S 态覆盖结果到签名区（w9..w15 已在 S 态写过）----
    # ---- PASS ----
    # 先在同一行（0x8000_2008，不落在 tohost 的 8B 窗口）做一次 store，让
    # 「缺失→回填→写回」这条慢路径提前走完；再空转一拍数，等 L1D/L2 写缓冲
    # 排空。这样最后一笔 tohost store 是命中且通路空闲，harness 的 4 拍
    # retire-drain 窗口足够记下它（否则 lockstep 会比 ISS 少最后一条）。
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
err_illegal:    li a0, ERR_ILLEGAL
    j   err_exit
err_pf_res:     li a0, ERR_PF_RES
    j   err_exit
err_pf_nl:      li a0, ERR_PF_NL
    j   err_exit
err_pf_nap:     li a0, ERR_PF_NAP
    j   err_exit
err_pf_pb3:     li a0, ERR_PF_PB3
    j   err_exit
err_pf_u:       li a0, ERR_PF_U
    j   err_exit
err_pf_st:      li a0, ERR_PF_ST
    j   err_exit
err_pf_fetch:   li a0, ERR_PF_FETCH
    j   err_exit
err_dev_fetch:  li a0, ERR_DEV_FETCH
    j   err_exit
err_ad:         li a0, ERR_AD
    j   err_exit
err_2m:         li a0, ERR_2M
    j   err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
6:  j       6b

# =============================================================================
# M 态陷阱入口
#   - cause 1（fetch AF）：跳回 s10（重启点）
#   - 其余：记录 cause/tval，跳过出错指令
#   - cause 9（S 态 ecall）：进入 m_cont
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    csrr    t4, mtval
    mv      s7, t5
    mv      s6, t4
    addi    s11, s11, 1
    li      t0, 9
    beq     t5, t0, m_ecall_done
    li      t0, 1
    beq     t5, t0, m_flt_resume
    addi    t6, t6, 4
    csrw    mepc, t6
    mret
m_flt_resume:
    csrw    mepc, s10
    mret
m_ecall_done:
    la      t0, m_cont
    csrw    mepc, t0
    li      t0, 0x1800                # MPP = M
    csrs    mstatus, t0
    mret

# =============================================================================
# S 态陷阱入口
#   - cause 12/13/15（页错误）/ 1/5/7（访问错误）：记录后跳过
#   - cause 12（取指页错误）与 cause 1（取指访问错误）：跳回 s10
# =============================================================================
    .balign 4
s_handler:
    csrr    t5, scause
    csrr    t6, sepc
    csrr    t4, stval
    mv      s7, t5
    mv      s6, t4
    addi    s5, s5, 1
    li      t0, 12
    beq     t5, t0, s_flt_resume
    li      t0, 1
    beq     t5, t0, s_flt_resume
    addi    t6, t6, 4
    csrw    sepc, t6
    sret
s_flt_resume:
    csrw    sepc, s10
    sret
