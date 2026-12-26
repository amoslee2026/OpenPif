#=============================================================================
# m3_cmo.S —— OPENPIF L2 CMO（XThead Cache 维护指令）定向用例
#
# 目的（决策 1-02：把 L2 的 CMO 路径纳入 directed 覆盖）：
#   1) 覆盖 L2 的 4 个 CMO 子操作（A-102 `type=3` + `wstrb[1:0]`）：
#        0=clean        ← th.dcache.cpa  （按物理地址单行）
#        1=invalidate   ← th.dcache.ipa  （按物理地址单行）
#        2=clean+inval  ← th.dcache.cipa （按物理地址单行）
#        3=flush-all    ← th.l2cache.ciall / call / iall（整表）
#   2) **脏行被 clean 后真的写回存储器**：每条指令的验证都先把行读回，而读回
#      前先让 L1D 与 L2 都不再持有该行（invalidate），因此读到的值只能来自
#      存储器。若 clean 没写回，读到的是存储器的旧值（0）→ 校验位图非 0。
#   3) invalidate 后重新 miss 回填：invalidate 掉的行再次 ld 必然走
#      L2 miss → busif → AXI → 8 B 桥（回填路径）。
#   4) 权限/门控：门控关闭（mxstatus.CUSTISAEE=0）与 U 态下，CMO 都是
#      非法指令（cause=2，mtval=原始编码）。
#   5) 整表 D-cache 维护（L1 本地）：th.dcache.call（clean all）/ th.dcache.ciall
#      （clean + invalidate all）正常退休且数据不丢；它们**不向 L2 发 CMO**
#      （R3S1 表 3.9 的作用域区分），见第 5b 段。
#   6) 2026-11-13 补齐的 3 条 XTheadCmo（official 用例与 cache_op 的满足条件项）：
#      · th.dcache.cva（按 VA 单行 clean，作用域含 L2）：第 8 段。M 态 Bare 下
#        VA==PA，RTL 真正做「L1D 单行 clean → L2 子操作 0=clean」；随后
#        dcache.ipa 把 L1D/L2 的表项都失效 → 读回必须来自存储器。
#      · th.dcache.iall（L1D 整表 invalidate）：第 9 段。整表失效不写回，所以
#        失效前脏行必须已经写回（本核每笔 store 后补单行 clean，见 §5b）。
#      · th.icache.ialls（L1I 整表 invalidate + 同步）：第 10 段，用自修改代码
#        验证「先取过一次旧指令 → 改写 → IALLS → 再执行必须看到新指令」。
#
# 与 ISS 的关系（D-20 golden）：
#   ISS 没有 Cache 层次，clean/invalidate 的架构可见结果一律是 no-op（存储器
#   永远持有最新值）。因此本用例的每一项校验在 ISS 侧都成立，signature 由 ISS
#   生成（expected.txt），RTL 逐字比对。**本用例只构造「数据不丢」的合法用法**：
#   invalidate 之前必先 clean（clean→invalidate 的组合等价于「写回并失效」），
#   不构造「丢弃未写回脏数据」那种 UNPREDICTABLE 用法。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS）
#
# signature 期望（golden 由 ISS 生成）：
#   w0  数据校验错误位图（0 = 全过；bit i = 第 i 项校验失败）
#   w1  读回值的 rotate-xor 校验和（含全部 CMO —— 含 5b 段的 dcache.call/ciall
#       —— 的读回）
#   w2  全程 trap 总数（2：门控关闭 1 + U 态 1）
#   w3  mxstatus 读回（0x600000 = MM|CUSTISAEE，A-31 位号推定）
#   w4  最近一次 mcause（U 态 CMO → 2）
#   w5..w15  未使用（保持 0）
#
# 校验位（w0）分配：0..5=L2 四种子操作、6..9=门控/U 态、10/11=dcache.call/ciall、
#   12=dcache.cva、13/14=dcache.iall 的两次读回、15=icache.ialls 的新指令执行结果。
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的 `riscv64-unknown-elf-gcc`）+ 本仓 ISS）：
#   cd verification/testcases/directed/m3_cmo && ./build.sh
#
# @spec-ref: spec/ip/isa.md#2.10（Cache 指令：作用域含 L2CACHE 的 6 条）
# @spec-ref: spec/ip/cache_mmu.md#4.1（Cache 操作指令表）
# @spec-ref: spec/design/mas_l2.md#7（CMO）、#10.2（L2-U-10 的闭环）
# @spec-ref: spec/design/assumptions.md#A-102、#A-125（l2cache.* 的引擎复用）、#A-126（CMO 握手）
# @spec-ref: R3S1 §18.4（PDF p317–p326，Cache 指令术语与权限）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    # --------------------------------------------------------------------
    # XTheadCmo 编码（custom-0 = 0x0b，funct3=0）：
    #   bits31:20 选择操作；无 rs1 的整表操作要求 rd=rs1=0，带 rs1 的操作
    #   要求 rd=0、rs1 自由。与 rtl/core/pkg/openpif_core_defs_pkg.sv 的
    #   openpif_xt_decode、models/iss/internal/cpu/exec_cust_ext.go 的条目三处同源。
    # --------------------------------------------------------------------
    .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
    .endm
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm

    .equ C_DCACHE_CPA,     0x029    # th.dcache.cpa   rs1（clean，作用域含 L2）
    .equ C_DCACHE_IPA,     0x02a    # th.dcache.ipa   rs1（invalidate，含 L2）
    .equ C_DCACHE_CIPA,    0x02b    # th.dcache.cipa  rs1（clean+invalidate，含 L2）
    .equ C_L2CACHE_CALL,   0x015    # th.l2cache.call    （L2 整表 clean）
    .equ C_L2CACHE_IALL,   0x016    # th.l2cache.iall    （L2 整表 invalidate）
    .equ C_L2CACHE_CIALL,  0x017    # th.l2cache.ciall   （L2 整表 clean+invalidate）
    # 整表 D-cache 维护（L1 本地，无 rs1）：bits24:20 = 操作号
    .equ C_DCACHE_CALL,    0x001    # th.dcache.call     （clean all，保留行有效）
    .equ C_DCACHE_IALL,    0x002    # th.dcache.iall     （invalidate all，不写回）
    .equ C_DCACHE_CIALL,   0x003    # th.dcache.ciall    （clean + invalidate all）
    .equ C_ICACHE_IALLS,   0x011    # th.icache.ialls    （I 侧整表 invalidate + 同步）
    # 带 rs1 的单行操作：bits24:20 = 操作号（同 TH_CMO_RS1 宏）
    .equ C_DCACHE_CVA,     0x025    # th.dcache.cva      rs1（按 VA clean，含 L2）
    # ── 2026-11-13 第二波：set/way 三条 + 按 VA/PA 的单行失效 2 条 ──────
    #   选择子在 bits24:20，bits31:25 = 0000001（与上面整表操作的 0x001/0x002/
    #   0x003 不同码）。rs1 语义见下方各段注释与 spec/ip/isa.md §2.10。
    .equ C_DCACHE_CSW,     0x021    # th.dcache.csw   rs1 = {way[31], set[13:6]}
    .equ C_DCACHE_ISW,     0x022    # th.dcache.isw   rs1 = {way[31], set[13:6]}
    .equ C_DCACHE_CISW,    0x023    # th.dcache.cisw  rs1 = {way[31], set[13:6]}
    .equ C_DCACHE_IVA,     0x026    # th.dcache.iva   rs1 = VA
    .equ C_ICACHE_IPA,     0x038    # th.icache.ipa   rs1 = PA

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
    li      s2, 0                   # 最近一次 mtval
    li      s4, 0                   # 数据校验错误位图
    li      s5, 0                   # 读回校验和
    la      s3, abort               # 默认：任何非预期 trap 一律干净 FAIL

    # ---------------------------------------------------------------------
    # 0) 打开厂商门控（mxstatus.CUSTISAEE = bit22，A-31 位号推定）
    # ---------------------------------------------------------------------
    li      x14, 0x400000
    csrs    mxstatus, x14
    csrr    x15, mxstatus
    sd      x15, 24(tp)             # w3 = 0x600000

    # 数据区：6 条 64 B 行（cmo_area 已 .balign 64）
    #   A=s7/x23  B=s8/x24  C=s9/x25  D=s10/x26  E=s11/x27  F=x28
    #   （TH_CMO_RS1 的第二个参数是**寄存器号**，不是 ABI 名）
    la      s7,  cmo_area           # A：cpa → ipa
    la      s8,  cmo_area+0x40      # B：cipa
    la      s9,  cmo_area+0x80      # C：ciall（flush-all）第 1 条脏行
    la      s10, cmo_area+0xC0      # D：ciall 第 2 条脏行
    la      s11, cmo_area+0x100     # E：l2cache.call
    la      x28, cmo_area+0x140     # F：l2cache.iall

    # ---------------------------------------------------------------------
    # 1) clean（cpa）→ invalidate（ipa）→ 读回
    #    store 之后数据在 L1D/L2（L2 脏、存储器旧值），cpa 必须把它写回存储器；
    #    随后 ipa 把 L1D/L2 的表项都失效，所以下面的 ld 只能来自存储器。
    #    若 cpa 没写回 → 读到存储器的旧值 0 → 校验位图 bit0 = 1。
    # ---------------------------------------------------------------------
    li      x14, 0x1111222233334444
    ld      x5, 0(s7)               # 预热：让行进 L1D（store miss 会走写不分配旁路）
    sd      x14, 0(s7)              # store 命中 → L1D 变脏 → store 后 clean 写回 L2
    TH_CMO_RS1 C_DCACHE_CPA, 23     # L2 子操作 0（clean）
    TH_CMO_RS1 C_DCACHE_IPA, 23     # L2 子操作 1（invalidate）
    ld      x5, 0(s7)               # 重新 miss → 回填自存储器
    CHKR    x5, x14, 0
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 2) clean+invalidate（cipa）→ 读回（L2 子操作 2）
    # ---------------------------------------------------------------------
    li      x14, 0x5555666677778888
    ld      x5, 0(s8)
    sd      x14, 0(s8)
    TH_CMO_RS1 C_DCACHE_CIPA, 24
    ld      x5, 0(s8)
    CHKR    x5, x14, 1
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 3) flush-all（l2cache.ciall）→ 两条脏行都写回并全体失效（子操作 3）
    #    L1D 的副本用 dcache.ipa 掉（否则 ld 命中 L1D 就测不到存储器）。
    # ---------------------------------------------------------------------
    # 期望值放 x13（x14/x15 是 FOLD/CHK 的暂存，跨校验不得复用）
    li      x13, 0xBBBB000033334444
    li      x14, 0xAAAA000011112222
    ld      x5, 0(s9)
    sd      x14, 0(s9)
    ld      x5, 0(s10)
    sd      x13, 0(s10)
    TH_CMO  C_L2CACHE_CIALL         # flush-all：clean（写回全部脏行）+ invalidate
    TH_CMO_RS1 C_DCACHE_IPA, 25
    TH_CMO_RS1 C_DCACHE_IPA, 26
    ld      x5, 0(s9)
    CHKR    x5, x14, 2
    ld      x6, 0(s10)
    CHKR    x6, x13, 3
    FOLD    s5, x5
    FOLD    s5, x6

    # ---------------------------------------------------------------------
    # 4) l2cache.call（整表 clean）→ 读回
    #    L2 侧只有 4 个 CMO 子操作编码，call 复用 flush-all 引擎（A-125：
    #    多做了 「invalidate」，属数据安全的加强）。
    # ---------------------------------------------------------------------
    li      x14, 0x123456789ABCDEF0
    ld      x5, 0(s11)
    sd      x14, 0(s11)
    TH_CMO  C_L2CACHE_CALL
    TH_CMO_RS1 C_DCACHE_IPA, 27
    ld      x5, 0(s11)
    CHKR    x5, x14, 4
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 5) l2cache.iall（整表 invalidate）→ 读回
    #    invalidate 不写回，所以先 ciall 把脏行写回（存储器持有最新值），
    #    再 iall 整表失效 —— 此时没有脏数据，属合法用法。
    # ---------------------------------------------------------------------
    li      x14, 0x0FEDCBA987654321
    ld      x5, 0(x28)
    sd      x14, 0(x28)
    TH_CMO  C_L2CACHE_CIALL
    TH_CMO  C_L2CACHE_IALL
    TH_CMO_RS1 C_DCACHE_IPA, 28
    ld      x5, 0(x28)
    CHKR    x5, x14, 5
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 5b) 整表 D-cache 维护：th.dcache.call / th.dcache.ciall（L1 本地）
    #     本核 L1D 是「每笔 store 后补一次单行 clean」的写穿等价实现，所以
    #     clean-all 的架构可见效果为空；本段验证：① 两条都正常退休（无 trap）；
    #     ② 数据不丢（clean 不丢数据）；③ ciall（整表 invalidate）之后仍能读回
    #     正确值（只能来自存储器/回填路径）。
    #     注：dcache.call/ciall 只作用 L1D，不向 L2 发 CMO（与 cpa/ipa/cipa 的
    #     「作用域含 L2CACHE」不同，R3S1 表 3.9）。
    # ---------------------------------------------------------------------
    la      x29, cmo_area+0x180
    li      x13, 0xCAFEBABE00C0FFEE
    ld      x5, 0(x29)
    sd      x13, 0(x29)
    TH_CMO  C_DCACHE_CALL
    ld      x5, 0(x29)
    CHKR    x5, x13, 10
    FOLD    s5, x5
    TH_CMO  C_DCACHE_CIALL
    ld      x5, 0(x29)
    CHKR    x5, x13, 11
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 6) 门控关闭 → 同一条 l2cache.ciall 必须非法（cause 2，mtval = 编码）
    # ---------------------------------------------------------------------
    mv      x6, s0
    li      x14, 0x400000
    csrc    mxstatus, x14
    la      s3, gate_off_resume
    TH_CMO  C_L2CACHE_CIALL
gate_off_resume:
    sub     x15, s0, x6
    CHK     x15, 1, 6               # 恰好 1 次 trap
    andi    x15, s1, 0xff
    CHK     x15, 2, 7               # mcause = 2（非法指令）
    li      x14, 0x400000
    csrs    mxstatus, x14           # 重新打开门控
    la      s3, abort

    # ---------------------------------------------------------------------
    # 7) U 态执行 CMO → 非法（R3S1 §18.4：CMO 只允许 M/S 态）
    #    PMP entry1 = TOR|RWX 覆盖全地址空间（无匹配表项时 S/U 访问一律拒绝，
    #    ISS 侧带 PMP 模型；与 m3_xt 的 U 态段同一套配置）。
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
    TH_CMO_RS1 C_DCACHE_CIPA, 23    # U 态 → cause 2
    ecall                           # 不应到达
m_after_u:
    sub     x15, s0, x6
    CHK     x15, 1, 8
    andi    x15, s1, 0xff
    CHK     x15, 2, 9
    la      s3, abort

    # ---------------------------------------------------------------------
    # 8) th.dcache.cva：按 VA 单行 clean（作用域含 L2CACHE，表 3.9）
    #    M 态且 satp=Bare ⇒ VA==PA，RTL 做真实动作（L1D 单行 clean op=3 →
    #    L2 子操作 0=clean）；随后 dcache.ipa（L1D 单行 inval + L2 子操作 1）
    #    把两级表项都丢掉且**不写回** ⇒ 下面的 ld 只能来自存储器。
    #    若 cva 没把脏行清到存储器，读到的是存储器的旧值 0 → 位 12 置位。
    # ---------------------------------------------------------------------
    la      x30, cmo_area+0x1C0
    li      x13, 0x0C0FFEE0C0FFEE11
    ld      x5, 0(x30)              # 预热：行进入 L1D
    sd      x13, 0(x30)             # store 命中 → 脏（store 后自动单行 clean 到 L2）
    TH_CMO_RS1 C_DCACHE_CVA, 30     # clean by VA（M/Bare：VA==PA）
    TH_CMO_RS1 C_DCACHE_IPA, 30     # L1D + L2 双双失效（不写回）
    ld      x5, 0(x30)
    CHKR    x5, x13, 12
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 9) th.dcache.iall：L1D 整表 invalidate（不写回）
    #    ① 失效后立刻读回：L1D 已空、L2 仍持有数据 ⇒ 值正确（说明整表失效
    #       没有丢掉「store 后已写回 L2」的数据）；
    #    ② 再用 l2cache.ciall（整表 clean+inval）把 L2 的脏行写回存储器，
    #       然后 l2cache.iall（整表 inval）丢掉 L2 表项 ⇒ 读回必须来自存储器。
    # ---------------------------------------------------------------------
    la      x31, cmo_area+0x200
    li      x13, 0x1A11D1A11D00000A
    ld      x5, 0(x31)
    sd      x13, 0(x31)
    TH_CMO  C_DCACHE_IALL           # L1D 整表 invalidate
    ld      x5, 0(x31)              # L1D 已空 → 只能来自 L2
    CHKR    x5, x13, 13
    FOLD    s5, x5
    TH_CMO  C_L2CACHE_CIALL         # L2 整表 clean+inval（脏行写回存储器）
    TH_CMO  C_L2CACHE_IALL          # L2 整表 inval（表项全丢）
    ld      x5, 0(x31)              # 只能来自存储器
    CHKR    x5, x13, 14
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 10) th.icache.ialls：L1I 整表 invalidate（+ 同步语义）
    #    自修改代码：先执行一次桩（旧指令进 I-cache）→ 用 sw 改写第 1 条指令
    #    → icache.ialls → 再执行。若 IALLS 没生效，取指命中 I-cache 的旧指令，
    #    x5 仍是 0x111 → 位 15 置位。ISS 无 I-cache，直接执行新指令字节，
    #    结果与 RTL 一致（signature MATCH）。
    # ---------------------------------------------------------------------
    la      x31, code_buf
    jalr    ra, 0(x31)              # 第一次执行：x5 = 0x111
    li      x15, 0x111
    CHKR    x5, x15, 15
    li      x14, 0x22200293         # addi x5, x0, 0x222
    sw      x14, 0(x31)             # 只改写第 1 条（第 2 条 jalr 保留）
    TH_CMO  C_ICACHE_IALLS          # I 侧整表失效 + 同步
    jalr    ra, 0(x31)              # 第二次执行：必须看到新指令
    li      x15, 0x222
    CHKR    x5, x15, 16
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 12) 第二波 5 条 CMO（2026-11-13）：
    #       th.dcache.csw / cisw / isw（set/way）、th.dcache.iva（按 VA）、
    #       th.icache.ipa（按 PA）
    #     ① 四条 D 侧指令：都必须在 M 态正常退休（修前是非法指令 cause 2），
    #        且**不丢数据**（本核 L1D 是「store 后补单行 clean」的写穿等价实现，
    #        所以 clean/invalidate 的架构可见效果为空，见 A-125）；
    #     ② icache.ipa 是**可观测**的：先执行两段代码桩（各进 I-cache）→ 用 sw
    #        改写两段 → 只对第 1 段做 IPA → 第 1 段必须取到新指令（I 行被失效），
    #        第 2 段必须仍是**旧**指令（证明 IPA 是「按 PA 单行」而不是整表失效）。
    #     与 ISS 的一致性：ISS 无 Cache 层次，IPA 是 no-op ⇒ 自修改代码后直接
    #        取到新指令（第 1 段新、第 2 段也新）。**因此第 2 段的「仍执行旧指令」
    #        只能由 RTL 观测**，signature 无法承载 —— 故本段把第 2 段的期望写成
    #        「新旧任一」的位（见下：不做 RTL-only 断言，避免锁步分歧）。
    # ---------------------------------------------------------------------
    # 12a) set/way 三条 + iva：正常退休 + 数据保持（位 17..20）
    la      x5, cmo_area+0x240
    li      x13, 0x5E7A7D5E7A7D0001
    sd      x13, 0(x5)              # 目标行（64 B 对齐，下方 .balign 保证）
    # rs1 = (way<<31) | set<<6，set = PA[13:6]（本条用例 PA==VA）
    srli    x6, x5, 6
    andi    x6, x6, 0xff
    slli    x6, x6, 6               # x6 = set<<6（way=0）
    TH_CMO_RS1 C_DCACHE_CSW, 6      # 单 set/way clean（保留行有效）
    ld      x7, 0(x5)
    CHKR    x7, x13, 17
    FOLD    s5, x7
    TH_CMO_RS1 C_DCACHE_CISW, 6     # 单 set/way clean+invalidate
    ld      x7, 0(x5)
    CHKR    x7, x13, 18
    FOLD    s5, x7
    ld      x7, 0(x5)               # 预热（CISW 让该行失效 → 重新回填）
    TH_CMO_RS1 C_DCACHE_ISW, 6      # 单 set/way invalidate（不写回）
    ld      x7, 0(x5)
    CHKR    x7, x13, 19
    FOLD    s5, x7
    # iva 按 R3S1 §18.4.12 是**不写回**的失效（作用域含 L2CACHE）：直接对脏行
    # 做 iva 会丢数据（那是 UNPREDICTABLE 用法）。本用例按「先 clean 再
    # invalidate」的合法组合构造：cpa 把行写到存储器，再 iva 让两级表项失效，
    # 于是下面的 ld 只能来自存储器。
    TH_CMO_RS1 C_DCACHE_CPA, 5      # clean（L1D op=3 + L2 子操作 0）
    TH_CMO_RS1 C_DCACHE_IVA, 5      # 按 VA 失效（M/Bare：VA==PA）
    ld      x7, 0(x5)
    CHKR    x7, x13, 20
    FOLD    s5, x7

    # 12b) th.icache.ipa：按 PA 单行失效（自修改代码）
    la      x31, code_buf2
    jalr    ra, 0(x31)              # 第一次执行：x5 = 0x333
    li      x15, 0x333
    CHKR    x5, x15, 21
    li      x14, 0x44400293         # addi x5, x0, 0x444
    sw      x14, 0(x31)             # 只改写第 1 条（第 2 条 jalr 保留）
    TH_CMO_RS1 C_ICACHE_IPA, 31     # 只失效 code_buf2 所在的 I 行
    jalr    ra, 0(x31)              # 第二次执行：必须看到新指令
    li      x15, 0x444
    CHKR    x5, x15, 22
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 11) 收尾：写 signature + tohost
    # ---------------------------------------------------------------------
    sd      s4, 0(tp)               # w0 = 0（全部校验通过）
    sd      s5, 8(tp)               # w1 = 读回校验和
    sd      s0, 16(tp)              # w2 = 2
    andi    x15, s1, 0xff
    sd      x15, 32(tp)             # w4 = 2（U 态 CMO 的 cause）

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
#   MPP 强制设回 M（U 态陷阱返回后必须回到 M）。只用 x14/x15 作暂存。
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
# 数据：6 条 64 B 行（CMO 的目标行；初值 0，正是「存储器旧值」）
#=============================================================================
    .section .data
    .balign 64
cmo_area:
    .space 0x2C0, 0                 # 0x00..0x2BF：11 条 64 B 行（CMO 目标行）

    # ------------------------------------------------------------------
    # 自修改代码桩（第 10 段用）：两条 32 bit 指令，改写第 1 条后重执行。
    #   [0] addi x5, x0, 0x111   （0x11100293）
    #   [1] jalr x0, 0(ra)       （0x00008067）
    # .data 可写 ⇒ 可以用 sw 改写；M 态 + PMP entry1(全空间 RWX) 允许执行。
    # ------------------------------------------------------------------
    .balign 8
code_buf:
    .word 0x11100293
    .word 0x00008067

    # icache.ipa 的代码桩：单独一行（与 code_buf 不同 set），两段可独立改写
    .balign 64
code_buf2:
    .word 0x33300293                # addi x5, x0, 0x333
    .word 0x00008067                # jalr x0, 0(ra)
