# =============================================================================
# m3_mmu_cov2.S —— MMU/PMP 补充定向用例（D-24 剩余未覆盖行的机制覆盖）
#
# 覆盖目标（机制，不是行号；行号见 README §1）：
#   C1. **PTE 落在 PMA 段 6**（PA 0x40_0000_0000）：非叶 PTE 指向不可访问物理区，
#       页表读必须回 **load access fault（5）**，MUST NOT 把读请求发到存储器通道。
#       （缺陷 F1 的最小复现：RTL 若把 PTE 读发出去，harness 会报
#        `dmem address out of RAM`，用例直接 FAIL。）
#   C2. **非规范虚拟地址**（Sv39 下 VA[63:39] != VA[38] 符号扩展）：走查到 MM_VA_CHK
#       即回 **page fault（13）**，不读任何 PTE（两个方向各一次：高位为 1 / 高位为 0）。
#   C3. **NAPOT 的 k≥1 档**：8 KiB NAPOT 表项（`pmpaddr[9]=1, [10]=0`）；
#       此前所有用例只用 TOR 或 4 KiB NAPOT（k=0），k 累加分支从未执行。
#   C4. **NAPOT 的「全 1」保留编码**：`pmpaddr[PA_W-3:9]` 全 1 → 保留档，
#       不匹配任何地址（表 6.8 末档）。
#   C5. **表 19.1 全 16 行**（Smepmp MML）：16 个 NAPOT 表项分别配置
#       {L,R,W,X} = 0000…1111，M 态逐个做 load/store，按表 19.1 的
#       `m_r`/`m_w` 判允许/拒绝（拒绝 = access fault 5/7）。
#
# 内存映射（RAM 1 MiB @ 0x8000_0000）：
#   0x8000_0000 代码        0x80002000 signature (16×8B)   0x80001000 tohost
#   0x8000_4000 根页表      0x8001_0000 表 19.1 的 16×4 KiB NAPOT 区
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|err → FAIL（err 见 ERR_*）。
#
# @spec-ref spec/ip/memory_model.md §3.3（走查/PTE 地址）、§4.1-§4.6（PMA/PMP/Smepmp）
# @spec-ref spec/design/mas_memory.md §3.8（Smepmp 表 19.1 查表）
# @spec-ref R3S1 §6.2.3（页表遍历地址）、§19.1.4（mseccfg / pmpcfg）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,       0x80002000
    .equ TOHOST,    0x80001000
    .equ ROOT_PT,   0x80004000
    .equ VA_SEG6,   0x1C0000000          # root[7] 非叶 → PA 0x40_0000_0000（段 6）
    .equ VA_NC_HI,  0x0000008000000000   # 非规范：bit39=1 而 bit38=0
    .equ VA_NC_LO,  0x0000004000000000   # 非规范：bit38=1 而 bit63:39=0
    .equ PA_TAB,    0x80010000           # 表 19.1 的 16 个 4 KiB 区起点

    .equ ERR_F1,    1                    # PTE 落段 6 没有回访问错误
    .equ ERR_NC,    2                    # 非规范 VA 没有回页错误
    .equ ERR_NAP,   3                    # NAPOT k≥1 / 保留档行为不符
    .equ ERR_TAB,   4                    # 表 19.1 判权与手册不符

# =============================================================================
# M 态启动：陷阱向量 / PMP 第 1 阶段 / 页表
# =============================================================================
_start:
    li      tp, SIG
    la      t0, m_handler
    csrw    mtvec, t0

    # ---- PMP 第 1 阶段：单条 TOR 覆盖 [0, 0x1_0000_0000)，L=0 / RWX ----
    #   目的：把 PMP 从 C1/C2 的判据里排除（两段的结论只能来自 PMA / 规范地址检查）
    li      t0, 0x3FFFFFFFFF             # pmpaddr = PA[39:2] 全 1
    csrw    pmpaddr0, t0
    li      t0, 0x0F                     # e0 = TOR | RWX, L=0
    csrw    pmpcfg0, t0

    # ---- 根页表 ----
    # I-553：C1 期望「PTE 落在 SO=1（不可存放页表）的物理段」回 access fault。
    # PTW-PMA 判定现在要求**明确命中** SO=1 段（M-V3），而复位 sysmap 的段 6
    # 只覆盖 PA 0x4000_0000（4 KB），不覆盖本例用的 PA 0x40_0000_0000 ⇒ 这里
    # 用段 7 把它显式声明出来：base = 0x40_0000_0000 >> 12 = 0x4_000_000、
    # size = 0（4 KB）、attr = 0x099（ATTR_IO：so=1、io=1）。
    li      t0, 0x20000000099      # base<<15 = 0x200_0000_0000, | attr 0x099
    csrw    0x7cf, t0

    li      s0, ROOT_PT
    li      t0, (0x80000 << 10) | 0xCF   # root[2]：1 GiB 恒等叶（代码/签名/tohost）
    sd      t0, 16(s0)
    # root[7]：**非叶**，PPN = 0x4_000_000 ⇒ 下一级页表在 PA 0x40_0000_0000（段 6）
    li      t0, 0x1000000001             # {PPN, V=1}
    sd      t0, 56(s0)
    sd      zero, 0(s0)

    li      t0, 8                        # satp.MODE = Sv39
    slli    t0, t0, 60
    li      t1, (ROOT_PT >> 12)
    or      t0, t0, t1
    csrw    satp, t0

    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    mret

# =============================================================================
# S 态：C1（PTE 落段 6）+ C2（非规范 VA）
# =============================================================================
s_entry:
    sfence.vma zero, zero

    # ---- C1：PTE 地址 0x40_0000_0000 落在 PMA 段 6（不可访问）----
    li      s7, 0
    li      s0, VA_SEG6
    ld      a0, 0(s0)                    # 期望：load access fault 5
    sd      s7, 0(tp)                    # w0
    li      t0, 5
    bne     s7, t0, err_f1

    # ---- C2a：非规范 VA（bit39=1、bit38=0）→ 页错误 13 ----
    li      s7, 0
    li      s0, VA_NC_HI
    ld      a1, 0(s0)
    sd      s7, 8(tp)                    # w1
    li      t0, 13
    bne     s7, t0, err_nc

    # ---- C2b：非规范 VA（bit38=1、bit63:39=0）→ 页错误 13 ----
    li      s7, 0
    li      s0, VA_NC_LO
    ld      a2, 0(s0)
    sd      s7, 16(tp)                   # w2
    li      t0, 13
    bne     s7, t0, err_nc

    ecall                                # → M（cause 9）

# =============================================================================
# M 态中继：关分页 → C3/C4（NAPOT k≥1 与保留编码）→ C5（表 19.1 全 16 行）
# =============================================================================
m_cont:
    csrw    satp, zero                   # 回 Bare

    # ---- C3/C4：NAPOT 8 KiB（adr[9]=1）与 NAPOT 全 1（保留）----
    li      t0, 0x20000200               # 8 KiB NAPOT @0x8000_0000（代码+签名）
    csrw    pmpaddr0, t0
    li      t0, 0x20001200               # 8 KiB NAPOT @0x8000_4000（页表）
    csrw    pmpaddr1, t0
    li      t0, 0x3FFFFFFFFF             # pmpaddr[PA_W-3:9] 全 1 → 保留编码
    csrw    pmpaddr2, t0
    li      t0, 0x00191F1F               # e2=NAPOT|R e1=NAPOT|RWX e0=NAPOT|RWX
    csrw    pmpcfg0, t0
    li      s7, 0
    li      s0, SIG
    ld      a0, 0(s0)                    # 命中 e0（k=1 档）
    li      s0, ROOT_PT+8
    ld      a0, 0(s0)                    # 命中 e1（k=1 档）
    li      s0, 0x80013000               # 表外 + 保留档 e2（全 1 不匹配）
    ld      a0, 0(s0)
    sd      s7, 24(tp)                   # w3：期望 0（三笔都不应陷阱）
    bne     s7, zero, err_nap

    # ---- C5：表 19.1 全 16 行 ----
    #   关键约束：mseccfg.MML=1 之后「未命中任何表项 → 一律拒绝」（含 M 态），
    #   所以代码页 / signature 页 / tohost 页必须先各自被一条表项覆盖，
    #   且代码页那条必须给 M 态 X 权限（表 19.1 里只有 1001/1010/1011/1101
    #   四行带 m_x）。这里选：
    #     e0 代码页   0x8000_0000 NAPOT L=1,R=0,W=1,X=1（行 1011：m_r=1,m_x=1）
    #     e1 签名页   0x80002000 NAPOT L=1,R=1,W=1,X=0（行 1110：m_r=m_w=1）
    #     e2 tohost 页 0x80001000 NAPOT L=1,R=1,W=1,X=0（行 1110）
    #     e3 被测页   0x8001_0000 NAPOT，每轮按 {L,R,W,X} 重写（RLB=1 → 可改）
    li      t0, 4                        # mseccfg.RLB = 1（此刻无 L=1）
    csrw    mseccfg, t0
    li      t0, 0x20000000               # e0 = 0x8000_0000 >> 2（4 KiB NAPOT）
    csrw    pmpaddr0, t0
    li      t0, 0x20000400               # e1 = 0x80002000 >> 2
    csrw    pmpaddr1, t0
    li      t0, 0x20000800               # e2 = 0x80001000 >> 2
    csrw    pmpaddr2, t0
    li      t0, 0x20004000               # e3 = 0x8001_0000 >> 2（被测区）
    csrw    pmpaddr3, t0
    li      t0, 0x009B9B9E               # e2/e1 = 1110（NAPOT,L）e0 = 1011，e3 稍后填
    csrw    pmpcfg0, t0
    li      t0, 5                        # mseccfg = {RLB, MML}
    csrw    mseccfg, t0

    li      s11, 0                       # 结果位图：bit(2i)=load 允许，bit(2i+1)=store 允许
    li      s1, 0                        # i = {L,R,W,X} 的取值
    li      t2, PA_TAB                   # 被测地址固定（e3 覆盖的 4 KiB 页）
    li      a3, 16
tab_loop:
    # e3 的 cfg 字节 = 0x18（A=NAPOT）| L(idx[3])<<7 | R(idx[2])<<0 | W(idx[1])<<1 | X(idx[0])<<2
    srli    t1, s1, 3
    slli    t1, t1, 7                    # L → bit7
    andi    a1, s1, 4
    srli    a1, a1, 2
    or      t1, t1, a1                   # R → bit0
    andi    a1, s1, 2
    or      t1, t1, a1                   # W → bit1
    andi    a1, s1, 1
    slli    a1, a1, 2
    or      t1, t1, a1                   # X → bit2
    ori     t1, t1, 0x18
    slli    t1, t1, 24
    li      t0, 0x009B9B9E
    or      t0, t0, t1
    csrw    pmpcfg0, t0                  # 重写被测表项（RLB=1 → 已锁表项也可改）
    slli    t4, s1, 1
    li      t3, 1
    sll     t3, t3, t4                   # bit(2i)
    li      s7, 0
    ld      a0, 0(t2)
    bne     s7, zero, 1f
    or      s11, s11, t3
1:
    slli    t3, t3, 1                    # bit(2i+1)
    li      s7, 0
    sd      zero, 0(t2)
    bne     s7, zero, 2f
    or      s11, s11, t3
2:
    addi    s1, s1, 1
    bne     s1, a3, tab_loop

    sd      s11, 32(tp)                  # w4
    li      t0, 0x754000F0               # 表 19.1 的 m_r/m_w 位图（见 README §1.5）
    bne     s11, t0, err_tab

    li      t1, 1
    # 退出前关分页（见 m3_fault 同注）：A-230 让超级页的属性取页基址段，
    # DRAM 段的 cacheable 属性会把 tohost 写吞进 L1D ⇒ harness 看不到。
    csrw    satp, zero
    sfence.vma zero, zero
    li      t0, TOHOST
    sd      t1, 0(t0)
3:  j       3b

# =============================================================================
# 错误出口：tohost = (1<<16) | code
# =============================================================================
    .balign 4
err_f1:     li a0, ERR_F1
    j   err_exit
err_nc:     li a0, ERR_NC
    j   err_exit
err_nap:    li a0, ERR_NAP
    j   err_exit
err_tab:    li a0, ERR_TAB
    j   err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    # 退出前关分页（见 m3_fault 同注）：A-230 让超级页的属性取页基址段，
    # DRAM 段的 cacheable 属性会把 tohost 写吞进 L1D ⇒ harness 看不到。
    csrw    satp, zero
    sfence.vma zero, zero
    li      t0, TOHOST
    sd      a0, 0(t0)
4:  j       4b

# =============================================================================
# M 态陷阱入口
#   cause 9（S 态 ecall）→ 续点 m_cont
#   其余：记录 mcause 到 s7，跳过出错指令
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    mv      s7, t5
    li      t0, 9
    beq     t5, t0, m_ecall
    addi    t6, t6, 4
    csrw    mepc, t6
    mret
m_ecall:
    la      t0, m_cont
    csrw    mepc, t0
    li      t1, 0x1800
    csrs    mstatus, t1                  # MPP = M
    mret
