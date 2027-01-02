# =============================================================================
# m3_csr_ext.S —— 扩展 CSR 配置面 + 平台 ID 只读 CSR 的读回定向用例
#
# 目的（plan/gap_closure.md 的 GC-08 / GC-09 / GC-11「锦上添花」空白）：
# openpif_csr 已实现了 ~25 个厂商扩展地址与 4 个平台 ID 常量，但既有 testcases 里
# 没有任何用例读写它们。本用例只跑 M 态（不建页表、不进 S/U 态），逐条做
# 「写 → 读回」与只读/非法访问断言。每段的机制说明与 RTL 位置见同目录 README.md。
#
#   A. 平台 ID（只读常量）：
#      A.1 mvendorid = 0x5B7（厂商 A JEDEC 厂商号）
#      A.2 marchid / mimpid / mconfigptr = 0；mcpuid(0xFC0) = **未实现** ⇒ 读 cause 2
#      A.3 misa = 0x8000_0000_0014_112f | V<<21（RV64 + I/M/A/F/D/C + **B=1**
#          + S/U，X=0），BASE 与 as-built 常量逐位一致：
#          rtl/common/openpif_params_pkg.sv 的 `MISA = MISA_BASE | (ENABLE_RVV ? V : 0)`
#          （同文件是逐位绑定表：bit1 B ← M2，Zba/Zbb/Zbc/Zbs 已交付）。
#          **V（bit21）随构建**：用户决策 1-02 起 ENABLE_RVV 默认 1 ⇒ V=1；
#          `-DOPENPIF_RVV_DIS` 对照构建 ⇒ V=0。因此本段钉的是不变量
#          `(misa & ~V) == BASE` 且 `misa ∈ {BASE, BASE|V}`（+ 写后重读不变），
#          不再把 V=0 当常量（2026-12-04 修正；V 位本身的正/反向契约由 m5_rvv
#          与 ext 用例 rvv_illegal 覆盖）。
#      A.4 mrvbr(0x7C7) = **未实现**（as-built）⇒ 读必须 cause 2、mtval = 指令编码
#          （mas_lpm.md §6.3；旧期望「= RESET_PC 0x8000_0000」是未落地的设计值）
#   B. 扩展配置面（RW 存储）逐个「写 → 读回」：
#      B.1 mcins(0x7D2) / mcindex(0x7D3) = 全 64 位存储（写→读回）；
#          mcdata0(0x7D4) / mcdata1(0x7D5) = **只读**（手册 §19.4.3.3）：读 0、
#          写投递 cause 2（I-111：E1 按 CSR 地址拦截 01 编码的只读地址）；
#          写完再重读 mcins，抓地址混叠
#      B.2 mhint(0x7C5)：只存实现位（MHINT_WMASK = bit19|14:13|8|5|3|2）：
#          bit19 逐位置/清；写手册 §16.1 推荐值 → 读回 0x0008_212C
#      B.3 mcper(0x7D9) / B.4 mzoneid(0x7F5) / B.5 mllcpid(0x7F6)：本 RTL
#          **未实现**（f_csr_exists 未认领）⇒ 读必须 cause 2、mtval = 指令编码
#      B.6 mcor(0x7C2)：操作位脉冲、不存储（读恒 0）
#   C. 负例（非法指令，cause 2，mtval = 指令字）：
#      C.1 写只读编码 CSR mvendorid（[11:10]=2'b11）
#      C.2 写只读编码 CSR mcpuid（0xFC0）
#      C.3 写**未实现**的只读编码地址 0xFFF（RTL 按 RO 编码拦截；ISS 按
#          「未登记地址」拦截 → 两侧都是 cause 2 + mtval=本指令编码）
#      C.4 读**未实现**地址 0x7FF（规范 §2.2：未实现 CSR 的读也非法；RTL 由
#          `csr_unimpl` 判据拦截，ISS 由 exec_csr.go 的 !ok 分支拦截）
#
# 与 ISS 分叉、因此**不纳入**断言的语义（详见 README §4）：
#   - mcper 的位域掩码（写全 1 只应剩下 bit0）与复位值 1；
#   - mzoneid 的 44 位截断、mllcpid 的 3 位截断（写高位后读回应为 0）；
#   这些项在 ISS 侧是 `registerDumbRange`/掩码登记的存储面模型，
#   断言它们会破坏 golden signature 对拍，故按 README §4 的 waiver 口径排除。
#   （mcor 已按 RTL as-built 改为操作位自清 + 单拍脉冲，读回恒 0，不再是分叉项。）
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致，RAM 1 MiB）：
#   0x8000_0000 程序（入口）/ 0x80002000 signature（16×8B）/ 0x80001000 tohost
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|err → FAIL（err 见 ERR_*）。
#
# @spec-ref spec/ip/csr.md（M 模式 CSR 集、访问权限、mtval = 原始编码）
# @spec-ref spec/ip/exceptions.md §1.3（cause 编码）、§2.5（mtval）
# @spec-ref spec/design/iss_matrix_csr.md §3.2（哑寄存器策略）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,    0x80002000
    .equ TOHOST,      0x80001000

    .equ ERR_VENDORID,  1
    .equ ERR_ZERO_ID,   2
    .equ ERR_MISA,      3
    .equ ERR_MRVBR,     4
    .equ ERR_MCINS,     5
    .equ ERR_MCINDEX,   6
    .equ ERR_MCDATA0,   7
    .equ ERR_MCDATA1,   8
    .equ ERR_MHINT,     9
    .equ ERR_MCPER,    10
    .equ ERR_MZONEID,  11
    .equ ERR_MLLCPID,  12
    .equ ERR_MCOR,     13
    .equ ERR_CAUSE,    14
    .equ ERR_TVAL,     15
    .equ ERR_COUNT,    16

# =============================================================================
# M 态启动（复位即 M 态，bare；无需页表）
# =============================================================================
_start:
    li      tp, SIG_BASE
    li      s11, 0                    # 全局陷阱计数
    li      s7, 0                     # 最近一次 mcause
    li      s6, 0                     # 最近一次 mtval
    la      t0, m_handler
    csrw    mtvec, t0

    # =========================================================================
    # A.1 mvendorid = 0x5B7（openpif_core_defs_pkg.sv:150）
    # =========================================================================
    csrr    a0, 0xf11
    li      t0, 0x5b7
    bne     a0, t0, err_vendorid
    sd      a0, 0(tp)                 # w0 = 0x5B7

    # =========================================================================
    # A.2 marchid / mimpid / mconfigptr = 0（pkg:78-81）；mcpuid 未实现 → cause 2
    # =========================================================================
    csrr    a0, 0xf12                 # marchid
    bnez    a0, err_zero_id
    mv      s0, a0
    csrr    a0, 0xf13                 # mimpid
    bnez    a0, err_zero_id
    or      s0, s0, a0
    csrr    a0, 0xf15                 # mconfigptr
    bnez    a0, err_zero_id
    or      s0, s0, a0
    sd      s0, 8(tp)                 # w1 = 0（三个已实现 ID 的 OR）

    # mcpuid(0xFC0)：**已实现**（2026-11-29 补齐平台 ID 组，@spec-ref spec/ip/csr.md:306）
    #   ——只读常量 0，读不陷入；写仍按 RO 编码 → cause 2（C.2 覆盖）。
    #   旧版按 as-built「未实现 ⇒ 读是非法指令」断言。
    csrr    a0, 0xfc0
    bnez    a0, err_cause
    sd      a0, 16(tp)                # w2 = 0（mcpuid 只读常量）

    # =========================================================================
    # A.3 misa：**不变量**校验（只读、只允许 BASE 或 BASE|V）
    #   BASE = 0x8000_0000_0014_112f（params_pkg 的 MISA_BASE：RV64 + I/M/A/F/D/C
    #   + B + S/U）。**V（bit21）随构建**：用户决策 1-02 后默认 ENABLE_RVV=1 ⇒ V=1，
    #   `-DOPENPIF_RVV_DIS` 构建 ⇒ V=0。旧版整字比较把 V=0 钉成常量，ENABLE_RVV
    #   默认打开后必然误报（2026-12-04 修正）。
    #   判据：① (misa & ~(1<<21)) == BASE（除 V 外逐位相同）；
    #         ② misa ∈ {BASE, BASE|V}（没有其它位被点亮）。
    #   V 位本身的正/反向契约分别由 m5_rvv（V=1 执行）与 ext 用例 rvv_illegal
    #   （V=0 对照构建）覆盖，这里不再重复钉值。
    # =========================================================================
    csrr    a0, 0x301                 # misa
    li      t0, 1
    slli    t0, t0, 63
    li      t1, 0x0014112f
    or      t0, t0, t1                # t0 = BASE（V=0）
    li      t2, 1
    slli    t2, t2, 21                # t2 = 1<<21（V）
    not     t3, t2
    and     t3, a0, t3                # misa & ~V
    bne     t3, t0, err_misa
    or      t3, t0, t2                # BASE | V
    beq     a0, t0, 1f                # V=0 构建
    bne     a0, t3, err_misa          # V=1 构建
1:
    sd      a0, 16(tp)                # w2 = misa（含 V，随构建）

    # 写 misa 静默忽略（A-32）：不陷入、值不变
    csrw    0x301, zero
    csrr    a1, 0x301
    bne     a1, a0, err_misa

    # =========================================================================
    # A.4 mrvbr(0x7C7)：**已实现**（2026-11-29 补齐，spec/csr.md:306）——只读镜像
    #     = RESET_PC[39:0] = 0x8000_0000，读取不陷入。旧版按「未实现 ⇒ cause 2」
    #     的 as-built 断言已随 RTL 落地更新：这里改成更强的**值**断言。
    # =========================================================================
    csrr    a0, 0x7c7
    li      t1, 0x0000000080000000
    bne     a0, t1, err_mrvbr
    sd      a0, 24(tp)                # w3 = 0x8000_0000（mrvbr 只读镜像）

    # =========================================================================
    # B.1 mcins/mcindex：全 64 位存储；mcdata0/1：只读（读 0、写静默丢弃）
    #     （读 mux openpif_csr.sv:791-794；写 openpif_csr.sv:1316-1319）
    # =========================================================================
    li      t0, 0x0123456789abcdef
    csrw    0x7d2, t0                 # mcins
    csrr    a0, 0x7d2
    bne     a0, t0, err_mcins
    sd      a0, 32(tp)                # w4

    li      t0, 0x0f1e2d3c4b5a6978
    csrw    0x7d3, t0                 # mcindex
    csrr    a0, 0x7d3
    bne     a0, t0, err_mcindex
    sd      a0, 40(tp)                # w5

    # mcdata0/1：**机器模式只读**（手册 §19.4.3.3「读写权限是机器模式只读」；
    # rtl/csr/pkg/openpif_csr_pkg.sv：不存储、读 0。I-111 起模块级与 E1 写拦截
    # 共用 pkg 的地址表 ⇒ 0x7D4/0x7D5 的写**投递 cause 2**（此前只静默丢弃）。
    # 断言：读恒 0 + 每次写各产生一次 cause 2 + 写后值仍 0。
    mv      s9, s11                   # 记下写前的陷阱计数
    csrr    a0, 0x7d4
    bnez    a0, err_mcdata0
    li      t0, 0xdeadbeefcafef00d
    csrw    0x7d4, t0                 # M-RO 写 ⇒ cause 2
    addi    t1, s9, 1
    bne     s11, t1, err_cause
    li      t1, 2
    bne     s7, t1, err_cause
    csrr    a0, 0x7d4
    bnez    a0, err_mcdata0
    sd      a0, 48(tp)                # w6 = 0

    csrr    a0, 0x7d5
    bnez    a0, err_mcdata1
    li      t0, 0x1122334455667788
    csrw    0x7d5, t0                 # M-RO 写 ⇒ cause 2
    addi    t1, s9, 2
    bne     s11, t1, err_cause
    li      t1, 2
    bne     s7, t1, err_cause
    csrr    a0, 0x7d5
    bnez    a0, err_mcdata1
    sd      a0, 56(tp)                # w7 = 0

    # 写完 4 个后重读 mcins：抓「地址错译 → 互相覆盖」的实现缺陷
    csrr    a0, 0x7d2
    li      t0, 0x0123456789abcdef
    bne     a0, t0, err_mcins

    # =========================================================================
    # B.2 mhint：**只存实现位**（MHINT_WMASK = bit19|14:13|8|5|3|2，
    #     rtl/csr/pkg/openpif_csr_pkg.sv:198-202；写掩码 csr.sv:864）
    #     2026-11-26 更正：旧版写 0x031E_A32C 后期望**原值**读回、并翻转
    #     bit40 —— 该位不在实现集（读 0、写忽略 ⇒ 实测 ERR_MHINT）。
    # =========================================================================
    csrw    0x7c5, zero
    csrr    a0, 0x7c5
    bnez    a0, err_mhint             # 复位 0

    li      t1, 1
    slli    t1, t1, 19                # bit19（实现位）
    csrs    0x7c5, t1
    csrr    a0, 0x7c5
    bne     a0, t1, err_mhint
    sd      a0, 64(tp)                # w8 = 0x0000_0000_0008_0000

    csrc    0x7c5, t1
    csrr    a0, 0x7c5
    bnez    a0, err_mhint

    li      t0, 0x031ea32c            # 手册 §16.1 推荐值
    csrw    0x7c5, t0
    csrr    a0, 0x7c5
    li      t0, 0x0008212c            # 0x031E_A32C & MHINT_WMASK
    bne     a0, t0, err_mhint

    # =========================================================================
    # B.3 mcper(0x7D9)：**已实现**（2026-11-29 补齐，@spec-ref spec/ip/csr.md:311）
    #     bit0 = SPER，复位 1；写 0/1 可读回。旧版按「未实现 ⇒ cause 2」断言。
    # =========================================================================
    csrr    a0, 0x7d9
    andi    a0, a0, 1
    li      t1, 1
    bne     a0, t1, err_mcper         # 复位 1
    csrw    0x7d9, zero
    csrr    a0, 0x7d9
    andi    a0, a0, 1
    bnez    a0, err_mcper
    li      t0, 1
    csrs    0x7d9, t0
    csrr    a0, 0x7d9
    andi    a0, a0, 1
    bne     a0, t0, err_mcper
    sd      a0, 72(tp)                # w9 = 1

    # =========================================================================
    # B.4 mzoneid(0x7F5)：**已实现**，[43:0] 存储、高位读 0（A-203 掩码）
    # =========================================================================
    li      t0, 0x0fffffffffff
    csrw    0x7f5, t0
    csrr    a0, 0x7f5
    bne     a0, t0, err_mzoneid
    csrw    0x7f5, zero
    csrr    a0, 0x7f5
    bnez    a0, err_mzoneid
    sd      a0, 80(tp)                # w10 = 0

    # =========================================================================
    # B.5 mllcpid(0x7F6)：**已实现**，[2:0] 存储（A-203 掩码）
    # =========================================================================
    li      t0, 7
    csrw    0x7f6, t0
    csrr    a0, 0x7f6
    bne     a0, t0, err_mllcpid
    li      t0, 0xfffffffffffffff8
    csrw    0x7f6, t0                 # 掩码外位写忽略
    csrr    a0, 0x7f6
    bnez    a0, err_mllcpid
    sd      a0, 88(tp)                # w11 = 0

    # =========================================================================
    # B.6 mcor(0x7C2)：**操作位自清 + 单拍脉冲**（as-built，I-119；@spec-ref
    #     spec/design/iss_matrix_csr.md:81）——写 1 后下一拍从 o_mcor_pulse 输出
    #     单拍脉冲、寄存器落库恒 0（读回恒 0），写入值不存储、写 0 亦不改变。
    #     脉冲消费方在 RTL 内部（cache 操作/失效），汇编只能验读回口径。
    # =========================================================================
    csrr    a0, 0x7c2
    bnez    a0, err_mcor              # 复位 0
    li      t0, 1
    csrs    0x7c2, t0
    csrr    a0, 0x7c2
    bnez    a0, err_mcor              # 自清：写 1 后读回 0
    li      t0, 4
    csrs    0x7c2, t0
    csrr    a0, 0x7c2
    bnez    a0, err_mcor              # 再写一组操作位仍读回 0
    csrw    0x7c2, zero
    csrr    a0, 0x7c2
    bnez    a0, err_mcor              # 写 0 不产生残留
    sd      a0, 96(tp)                # w12 = 0

    # =========================================================================
    # C.1 写只读编码 CSR mvendorid → cause 2，mtval = 本指令编码 0xF1129073
    #     （RO 编码判据 openpif_csr.sv:643；core 取 tval openpif_core.sv:2770-2773）
    # =========================================================================
    li      t0, 0
    csrw    0xf11, t0
    li      t1, 2
    bne     s7, t1, err_cause
    li      t1, 0xf1129073
    slli    t1, t1, 32
    srli    t1, t1, 32                # 32 位零扩展（mtval = {32'b0, insn}）
    bne     s6, t1, err_tval

    # =========================================================================
    # C.2 写只读编码 CSR mcpuid → cause 2，mtval = 0xFC029073
    # =========================================================================
    csrw    0xfc0, t0
    li      t1, 2
    bne     s7, t1, err_cause
    li      t1, 0xfc029073
    slli    t1, t1, 32
    srli    t1, t1, 32
    bne     s6, t1, err_tval

    # =========================================================================
    # C.3 写**未实现**的只读编码地址 0xFFF → cause 2，mtval = 0xFFF29073
    #     RTL：RO 编码拦截；ISS：地址未登记。两侧可观测行为一致。
    # =========================================================================
    csrw    0xfff, t0
    li      t1, 2
    bne     s7, t1, err_cause
    li      t1, 0xfff29073
    slli    t1, t1, 32
    srli    t1, t1, 32
    bne     s6, t1, err_tval

    # =========================================================================
    # C.4 读**未实现**地址 0x7FF → cause 2（特权规范 §2.2：未实现 CSR 的
    #     读与写都非法）。ISS 侧由 `exec_csr.go:87-90` 的 !ok 分支实现；
    #     RTL 侧由 openpif_csr 的 `csr_unimpl`（地址表 f_csr_impl 判据）实现。
    #     mtval 由两侧各自给出，只进 signature 对比，不在这里断言字面值。
    # =========================================================================
    csrr    a2, 0x7ff
    li      t1, 2
    bne     s7, t1, err_cause

    # =========================================================================
    # 收尾：陷阱计数 + 最后一次 cause/mtval 进 signature，然后 PASS
    # =========================================================================
    li      t1, 6
    bne     s11, t1, err_count
    sd      s11, 104(tp)              # w13 = 6（C 段 4 次 + mcdata0/1 两次 M-RO 写）
                                      #        自 2026-11-29 起 mrvbr/mcper/mzoneid/mllcpid/mcpuid
                                      #        进实现集，不再吃非法指令
    sd      s7, 112(tp)               # w14 = 2
    sd      s6, 120(tp)               # w15 = C.4（0x7FF 读）的 mtval

    li      t0, TOHOST
    sd      zero, 8(t0)               # 先把同一行的慢路径走完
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
err_vendorid:   li a0, ERR_VENDORID
    j   err_exit
err_zero_id:    li a0, ERR_ZERO_ID
    j   err_exit
err_misa:       li a0, ERR_MISA
    j   err_exit
err_mrvbr:      li a0, ERR_MRVBR
    j   err_exit
err_mcins:      li a0, ERR_MCINS
    j   err_exit
err_mcindex:    li a0, ERR_MCINDEX
    j   err_exit
err_mcdata0:    li a0, ERR_MCDATA0
    j   err_exit
err_mcdata1:    li a0, ERR_MCDATA1
    j   err_exit
err_mhint:      li a0, ERR_MHINT
    j   err_exit
err_mcper:      li a0, ERR_MCPER
    j   err_exit
err_mzoneid:    li a0, ERR_MZONEID
    j   err_exit
err_mllcpid:    li a0, ERR_MLLCPID
    j   err_exit
err_mcor:       li a0, ERR_MCOR
    j   err_exit
err_cause:      li a0, ERR_CAUSE
    j   err_exit
err_tval:       li a0, ERR_TVAL
    j   err_exit
err_count:      li a0, ERR_COUNT
    j   err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
6:  j       6b

# =============================================================================
# M 态陷阱入口：记录 cause/tval，计数，mepc += 4（本用例全是 4 字节指令）
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    csrr    t4, mtval
    mv      s7, t5
    mv      s6, t4
    addi    s11, s11, 1
    addi    t6, t6, 4
    csrw    mepc, t6
    mret
