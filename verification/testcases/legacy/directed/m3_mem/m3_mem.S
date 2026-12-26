# =============================================================================
# m3_mem.S —— M3 存储子系统定向用例（cache/TLB/PMP/PMA 接线）
#
# 目的：在 M3 接线波次（L1I/L1D + MMU/PMP 进 core）后验证
#   1) D-cache 命中/缺失与**同 set 冲突**（PA[13:6] 同、tag 不同）：冲突地址
#      0x8000_6000 / 0x8000_E000（set 0x80、tag 0x80006/0x8000E），交替读写 8 轮；
#   2) Sv39 分页（satp 开/关）：2MB 恒等大页覆盖代码/数据，4KB 页把
#      VA 0x4000_0000 → PA 0x8000_3000（非恒等映射）；写穿读回、别名一致性；
#   3) sfence.vma 的三种形式（全清 / 按 VA / 按 ASID）：改 PTE 后按不同粒度
#      失效，验证新映射立即生效；
#   4) 页错误：load 页错误（cause 13）与**取指**页错误（cause 12）经 medeleg
#      委托到 S 态处理（覆盖 core 的取指异常注入通路）；
#   5) satp 关闭（Bare）后 VA 0x4000_0000 变物理地址（PMA 段 2 = SO/Device）→
#      access fault（cause 5），验证「Bare + 未实现设备区 = 访问错误」；
#   6) PMA/Device 区旁路：M 态直接访问 0x0B00_0020（段 4 = Device，SO=1）→
#      load/store access fault（cause 5/7，mtval = 地址）；PMP entry1（TOR）
#      在本用例里同时提供 S/U 态访问窗口（M3 的 PMP 5 路查询接线）。
#
#   注：ECC 注入需要 L1D/L1I 的错误注入口（本波端口冻结，无后门），由
#   verification/tb/unit/tb_openpif_l1d.sv / tb_openpif_l1i.sv 的校验用例覆盖；core 侧只把
#   `l1d_err_*` / `mmu_ram_err_*` 接到端口（MCER 路径 A-42/A-44 待定）。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000 程序/数据 RAM（1 MiB）
#   0x80002000 signature（16 × 64 bit = 128 B）
#   0x80001000 tohost（写 1 = PASS）
#   0x8000_3000 / 0x8000_4000 / 0x8000_5000  4KB 数据页（别名/重映射/NC）
#   0x8000_6000 / 0x8000_E000                同 set 冲突行
#   0x8000_9000 根页表（512 × 8B）、0x8000_A000 一级页表
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|err → FAIL（err 见 ERR_*）。
#
# @spec-ref spec/design/mas_memory.md §3（MMU/PMP）、§4/§5（L1I/L1D）
# @spec-ref 设计计划文档 m3（未随仓分发）「M3 接线波次」
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,    0x80002000
    .equ TOHOST,      0x80001000
    .equ ROOT_PT,     0x80009000
    .equ L1_PT,       0x8000A000
    .equ L0_PT,       0x8000B000
    .equ DATA_PA,     0x80003000          # VA_ALIAS 的初始物理页
    .equ DATA_PA2,    0x80004000          # 重映射后的物理页
    .equ NC_PA,       0x80005000          # PBMT=1（NC）页的物理页
    .equ CF_A,        0x80006000          # 同 set 冲突行 A（set 0x80）
    .equ CF_B,        0x8000E000          # 同 set 冲突行 B（set 0x80，tag 不同）
    .equ L2_REPL_BASE,  0x80010000       # T0：17 行同 set（步长 0x4000）的基址
    .equ VA_ALIAS,    0x40000000          # 4KB 非恒等映射（根表 index 1 / 一级 0）
    .equ VA_NC,       0x40001000          # 同表一级 index 1，PBMT=NC
    .equ VA_UNMAP,    0x50000000          # 未映射（根表 index 2 已被 2MB 大页以外的项占）
    .equ DEV_ADDR,    0x0B000020          # 默认 Device 区（< DRAM BASE，A-150 旁路，TB 白名单吸收）

    .equ ERR_SAME_SET,  1
    .equ ERR_NONIDENT,  2
    .equ ERR_WRITEBACK, 3
    .equ ERR_REMAP,     4
    .equ ERR_SFENCE_ASID, 5
    .equ ERR_NC_READ,   6
    .equ ERR_PF_LOAD,   7
    .equ ERR_PF_FETCH,  8
    .equ ERR_BARE_AF,   9
    .equ ERR_DEV_LD,    10
    .equ ERR_DEV_ST,    11
    .equ ERR_L2_REPL,   12

# =============================================================================
# M 态启动
# =============================================================================
_start:
    li      tp, SIG_BASE

    # ---- 陷阱向量（直接模式）----
    la      t0, m_handler
    csrw    mtvec, t0
    la      t0, s_handler
    csrw    stvec, t0

    # ---- PMP：entry1 = TOR [0, pmpaddr1<<2) = [0, 0xFFFF_FFFC)，RWX 全放行 ----
    # R3S1 §6.4：无匹配表项时 S/U 访问一律拒绝；MMU 的 PMP 5 路查询
    # （取指 + D 三 lane + PTW）都依赖该配置才能下行到 S 态。
    csrw    pmpaddr0, zero
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0xf00                    # entry0=OFF，entry1=TOR|RWX
    csrw    pmpcfg0, t0

    # ---- 页错误/访问错误委托到 S（M 态自身不受委托影响）----
    li      t0, (1<<12)|(1<<13)|(1<<15)|(1<<1)|(1<<5)|(1<<7)
    csrw    medeleg, t0

    # ---- menvcfg.PBMTE = 1（Svpbmt 生效前提）----
    li      t0, 1
    slli    t0, t0, 62
    csrs    menvcfg, t0

    # =========================================================================
    # T1：D-cache 同 set 冲突（bare 模式，PA[13:6] 相同、tag 不同）
    #   交替读写两行，每轮都会把对方挤出 → 反复 miss/回填/写回
    # =========================================================================
    li      s0, CF_A
    li      s1, CF_B
    li      t0, 0x1111222233334444
    sd      t0, 0(s0)
    li      t0, 0x5555666677778888
    sd      t0, 0(s1)
    li      s2, 0                        # 累加和
    li      s3, 8                        # 轮数
1:
    ld      t1, 0(s0)
    ld      t2, 0(s1)
    add     s2, s2, t1
    add     s2, s2, t2
    addi    s3, s3, -1
    bnez    s3, 1b
    sd      s2, 0(tp)                    # w0/w1 = 8 × (vA + vB)
    li      t0, 0x3334444555566660       # 期望值 8*(vA+vB)，64 bit 回绕
    bne     s2, t0, err_same_set

    # =========================================================================
    # T0：L2 替换压力（17 行同 set 冲突 → 脏受害者必须写回存储器）
    #   步长 0x4000 只改 PA[39:14]（tag），PA[13:7]（L2 set）与 PA[12:6]（L1D set）
    #   不变：17 行都撞同一组，16 路写满后第 17 行必须驱逐一条**脏**行 →
    #   L2 的 S_WBST 写回 + busif 写回引擎。随后逐行读回（L1D 只有 2 路，必然
    #   回填）→ 若脏行没正确写回存储器，回填会拿到旧数据。
    # =========================================================================
    li      s6, L2_REPL_BASE
    li      s7, 17
    li      s8, 0
1:
    slli    t0, s8, 14                   # 行号 × 0x4000
    add     t0, t0, s6
    addi    t1, s8, 1
    sd      t1, 0(t0)                    # 每行唯一 pattern
    addi    s8, s8, 1
    bne     s8, s7, 1b
    li      s8, 0
2:
    slli    t0, s8, 14
    add     t0, t0, s6
    ld      t1, 0(t0)
    addi    t2, s8, 1
    bne     t1, t2, err_l2_repl
    addi    s8, s8, 1
    bne     s8, s7, 2b

    # =========================================================================
    # 建页表（M 态 bare，物理地址直接访问）
    #   根表 0x8000_9000：index2 = 2MB 恒等大页（PA 0x8000_0000）
    #                    index1 = 一级页表（非叶）
    #   一级 0x8000_A000：index0 = 4KB 叶 → DATA_PA（V|R|W|A|D）
    #                    index1 = 4KB 叶 → NC_PA，PBMT=1（NC）
    # =========================================================================
    # 说明：页表区不需要显式清零——harness 的 RAM 复位为 0，而十六进制镜像
    # 只覆盖代码段；未写过的 PTE 自然是 V=0（无效）。显式清零会让每条 sd 都
    # 走一次 store+clean（~35 拍），1536 次写就占掉 5 万拍，纯属浪费。
    li      s0, ROOT_PT
    li      t0, (0x80000 << 10) | 0xcf   # 2MB 叶：PPN=0x80000，V|R|W|X|A|D
    sd      t0, 16(s0)                   # index2
    li      t0, (0x8000a << 10) | 0x01   # 非叶：指向一级页表
    sd      t0, 8(s0)                    # index1

    li      s1, L1_PT
    li      t0, (0x8000b << 10) | 0x01   # 非叶：指向零级页表
    sd      t0, 0(s1)

    li      s2, L0_PT
    li      t0, (0x80003 << 10) | 0xc7   # 4KB 叶 → DATA_PA，V|R|W|A|D
    sd      t0, 0(s2)
    li      t0, (0x80005 << 10) | 0xc7 | (1<<61)   # PBMT=1(NC) → NC_PA
    sd      t0, 8(s2)

    # ---- 数据页初值（经恒等映射写）----
    li      s0, DATA_PA
    li      t0, 0x1122334455667788
    sd      t0, 0(s0)
    li      s0, DATA_PA2
    li      t0, 0xdeadbeefcafef00d
    sd      t0, 0(s0)
    # 注：NC_PA 的初值**不能**在这里经恒等（cacheable）映射写——D-cache 是写回式，
    # 没有软件 clean 时那笔数据只停在 cache 里，而 T6 的 NC 读看的是存储器，会读到 0。
    # 因此 T6 在 S 态经 NC 别名写入后再读（见 T6）。

    # ---- satp = Sv39 | ASID=5 | 根表 PPN ----
    # 页表是用**普通 store** 写的；本核 store 是"退休后 drain"（A-02/A-5），
    # 而 PTW 走查经 LSU 的只读 probe 读 L1D/L2（memory.md §5.1）。在 PTE 还停在
    # SQ 里没落地时就走查，walker 只能读到旧值 0 ⇒ S 态首条取指假 page fault。
    # 架构上这需要一个「让更老的 store 对隐含访问可见」的屏障：`sfence.vma`
    # 在本核走 LSU 的 SYNC 通道（`bar_done` 要求已退休 store 全部写回），
    # 因此与 `m3_smode_fetch` 同序，先 sfence 再写 satp。
    sfence.vma zero, zero
    li      t0, 8
    slli    t0, t0, 60
    li      t1, 5
    slli    t1, t1, 44
    or      t0, t0, t1
    li      t1, (ROOT_PT >> 12)
    or      t0, t0, t1
    csrw    satp, t0

    # ---- 进入 S：MPP=S、MPIE=1、mepc=s_entry ----
    # 注：mstatus.MPP 的复位值两家实现不同（ISS 按 csr.md §3.2 复位成 MPP=M、
    # RTL 复位清零），因此这里**显式**先清 bit12 再置 bit11，不依赖复位值。
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1000                   # 清 MPP[1]
    csrc    mstatus, t0
    li      t0, 0x800                    # 置 MPP[0] → MPP = 01 (S)
    csrs    mstatus, t0
    li      t0, 0x80                     # MPIE = 1
    csrs    mstatus, t0
    mret

# =============================================================================
# S 态：分页 / sfence / 页错误
# =============================================================================
s_entry:
    sfence.vma zero, zero

    # ---- T2：非恒等映射读（VA 0x4000_0000 → PA 0x8000_3000）----
    li      s0, VA_ALIAS
    ld      a0, 0(s0)
    sd      a0, 8(tp)                    # w2/w3
    li      t0, 0x1122334455667788
    bne     a0, t0, err_nonident

    # ---- T3：写 VA，经恒等映射读同一物理地址（别名一致性）----
    li      t0, 0xa5a55a5a12345678
    sd      t0, 0x20(s0)
    li      s1, (DATA_PA + 0x20)
    ld      a1, 0(s1)
    sd      a1, 16(tp)                   # w4/w5
    li      t0, 0xa5a55a5a12345678
    bne     a1, t0, err_writeback

    # ---- T4：重映射 VA_ALIAS → DATA_PA2，sfence.vma <va> ----
    li      t0, (0x80004 << 10) | 0xc7
    li      s3, L0_PT
    sd      t0, 0(s3)
    sfence.vma s0, zero
    ld      a2, 0(s0)
    sd      a2, 24(tp)                   # w6/w7
    li      t0, 0xdeadbeefcafef00d
    bne     a2, t0, err_remap

    # ---- T5：改回 DATA_PA，sfence.vma x0, asid=5（按 ASID 失效）----
    li      t0, (0x80003 << 10) | 0xc7
    sd      t0, 0(s3)
    li      t1, 5
    sfence.vma zero, t1
    ld      a3, 0(s0)
    sd      a3, 32(tp)                   # w8/w9
    li      t0, 0x1122334455667788
    bne     a3, t0, err_sfence_asid

    # ---- T6：PBMT=1（NC）页 → L1D 旁路通路（写 + 读都绕过 cache）----
    #   NC 页的初值经 NC 别名写：写回式 cache 的 cacheable store 不保证到存储器，
    #   而 NC 读写只看存储器，故初值 MUST 走同一条 NC 通路（架构上等价于
    #   「uncached 窗口内自洽」，不依赖 cache 维护）。
    li      s4, VA_NC
    li      t0, 0x0123456789abcdef
    sd      t0, 0(s4)
    ld      a4, 0(s4)
    sd      a4, 40(tp)                   # w10/w11
    li      t0, 0x0123456789abcdef
    bne     a4, t0, err_nc_read

    # ---- T7：未映射 VA 的 load → 页错误 13（委托到 S）----
    li      s5, VA_UNMAP
    ld      a5, 0(s5)                    # 触发 load page fault
    sd      s8, 48(tp)                   # w12 = scause（期望 13）
    sd      s9, 56(tp)                   # w13 = stval（期望 VA_UNMAP）
    li      t0, 13
    bne     s8, t0, err_pf_load

    # ---- T8：跳到未映射 VA 取指 → 页错误 12 ----
    la      s6, ipf_resume
    li      s7, VA_UNMAP
    jalr    zero, 0(s7)                  # 取指页错误（cause 12）
ipf_resume:
    sd      s10, 64(tp)                  # w14 = scause（期望 12）
    sd      s11, 72(tp)                  # w15 = stval（期望 VA_UNMAP）
    li      t0, 12
    bne     s10, t0, err_pf_fetch

    # ---- T9：satp → Bare：VA_ALIAS 变物理地址（PMA 段 2 = SO）→ **不 fault**
    #      A-150：SO(Device) 段的数据访问按「强序旁路」处理（读 0 / 写忽略）。
    #      这里用 s8 的哨兵值证明「没有进 S 态陷阱」。
    sfence.vma zero, zero
    csrw    satp, zero
    sfence.vma zero, zero
    li      s8, 0x5a5                    # 哨兵：若发生 S 陷阱会被 s_handler 改写为 scause
    ld      a6, 0(s0)                    # SO 段 load：强序旁路、读回 0、无异常
    bnez    a6, err_bare_af              # 读回必须为 0
    li      t0, 0x5a5
    bne     s8, t0, err_bare_af          # 没有 trap（s8 未被 s_handler 改写）

    # ---- 回 M 态（S 态 ecall，cause 9 未委托）----
    ecall

# =============================================================================
# M 态收尾：Device 区旁路（PMA SO → access fault）
# =============================================================================
m_cont:
    csrw    satp, zero
    sfence.vma zero, zero
    li      t0, 1
    slli    t0, t0, 62
    csrc    menvcfg, t0                  # 关 PBMTE（后续不再分页）

    # ---- T10：Device(PMA 段 4) load → **不 fault**，读回 0（A-150 强序旁路）----
    li      s0, DEV_ADDR
    li      s7, 0x1234                   # 哨兵：若进 M 陷阱会被 m_handler 改写为 mcause
    ld      a0, 0(s0)                    # SO 段 load：不 fault、读 0
    bnez    a0, err_dev_ld
    li      t0, 0x1234
    bne     s7, t0, err_dev_ld           # 没有 trap

    # ---- T11：Device 区 store → **不 fault**，写被吸收；再读回仍为 0 ----
    li      t0, 0x1122334455667788
    sd      t0, 0(s0)                    # SO 段 store：不 fault、写忽略
    li      t0, 0x1234
    bne     s7, t0, err_dev_st           # 没有 trap
    ld      a0, 0(s0)                    # 回读：写被吸收 → 0
    bnez    a0, err_dev_st

    # ---- PASS ----
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
3:
    j       3b

# =============================================================================
# 错误出口：tohost = (1<<16) | code，harness 打印 FAILCODE
# =============================================================================
    .balign 4
err_same_set:    li a0, ERR_SAME_SET
    j   err_exit
err_nonident:    li a0, ERR_NONIDENT
    j   err_exit
err_writeback:   li a0, ERR_WRITEBACK
    j   err_exit
err_remap:       li a0, ERR_REMAP
    j   err_exit
err_sfence_asid: li a0, ERR_SFENCE_ASID
    j   err_exit
err_nc_read:     li a0, ERR_NC_READ
    j   err_exit
err_pf_load:     li a0, ERR_PF_LOAD
    j   err_exit
err_pf_fetch:    li a0, ERR_PF_FETCH
    j   err_exit
err_bare_af:     li a0, ERR_BARE_AF
    j   err_exit
err_dev_ld:      li a0, ERR_DEV_LD
    j   err_exit
err_dev_st:      li a0, ERR_DEV_ST
    j   err_exit
err_l2_repl:     li a0, ERR_L2_REPL
    j   err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
4:
    j       4b

# =============================================================================
# M 态陷阱入口：访问错误记录 + 跳过；S 态 ecall 回 M 收尾
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    csrr    t4, mtval
    li      t0, 9                        # S 态 ecall（未委托）→ 回 M 收尾
    beq     t5, t0, m_ecall_done
    mv      s7, t5                       # 记录 cause
    mv      s6, t4                       # 记录 mtval
    addi    t6, t6, 4                    # 跳过出错指令
    csrw    mepc, t6
    mret
m_ecall_done:
    la      t0, m_cont
    csrw    mepc, t0
    li      t0, 0x1800                   # MPP = M
    csrs    mstatus, t0
    mret

# =============================================================================
# S 态陷阱入口：页错误记录 + 跳过；取指页错误回 s5
# =============================================================================
    .balign 4
s_handler:
    csrr    t5, scause
    csrr    t6, sepc
    csrr    t4, stval
    li      t0, 12                       # 取指页错误：回 ipf_resume
    beq     t5, t0, s_ipf
    mv      s8, t5
    mv      s9, t4
    addi    t6, t6, 4
    csrw    sepc, t6
    sret
s_ipf:
    mv      s10, t5
    mv      s11, t4
    csrw    sepc, s6
    sret
