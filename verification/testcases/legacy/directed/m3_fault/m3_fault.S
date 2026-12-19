# =============================================================================
# m3_fault.S —— 页错误 / 访问错误定向用例（M3 集成暴露的两类「挂死」回归）
#
# 两个待回归的现象（都表现为「之后不再退休任何指令」）：
#   D1 走查的 PTE 地址落在 PMA Device 段（SO=1）→ access fault。旧实现把错误
#      做成**驻留标志**（perr_pend），第一笔之后 PTW 就再也收不到响应、请求口
#      rdy 恒 0 → 整机死锁（mas_memory.md §5.9 缺陷 6）。
#   D2 「同一 VA 先 store 页错误（cause 15）、再取指页错误（cause 12）」之后
#      是否还能继续退休指令；以及更严格的互锁形态：store 页错误在 MEM 级提交
#      时，年轻取指异常的伪指令已经在飞（MEM 例外必须赢，且前端不能卡死）。
#
# 页表（S 态 + Sv39）：
#   根表 0x8000_9000：index0 = 非叶 → Device 段「页表」PA 0x0100_0000（D1）
#                    index1 = 一级页表（非叶）
#                    index2 = 2MB 恒等大页 [0x8000_0000, 0x8020_0000)
#   一级 0x8000_A000：index0 = 零级页表（非叶）
#   零级 0x8000_B000：index0 = 4KB 叶 → PA 0x8000_3000（读 RA）
#                    index2 = 4KB 叶 → PA 0x8000_0000（代码页别名，含 X，D2 用）
#                    index8 = 0（VA_UNMAP 无效）      index3/9 = 0（未映射）
#
# 段：
#   T1  sd  x, 0(VA_UNMAP)      → store 页错误 15（未映射 VA）
#   T2  jalr zero, 0(VA_UNMAP)  → **同一 VA** 取指页错误 12
#   T3  恢复后 5 条算术指令 → 必须继续退休
#   T4  D1：两笔 Device 段页表的走查都必须回 access fault 5，且**之后正常翻译
#       仍成功**（错误不驻留、PTW 不被卡死）——旧 RTL 在此处失败/挂死
#   T5  D2 的互锁形态：把一条 sd 放在代码页别名的最后一个字（0x4000_2FFC），
#       它的下一拍取指落在未映射的 0x4000_3000 → 取指异常伪指令与 store 页
#       错误在 MEM 提交相遇；handler 必须两次都进得来，恢复后继续退休
#
# 签名布局（每项 2 个 32 bit 字，小端）：
#   w0/w1 = T1 scause(15) / stval        w2/w3 = T2 scause(12) / stval
#   w4/w5 = T3 累加和(10)
#   w6/w7 = T4a scause(5)                w8/w9  = T4b scause(5)
#   w10/w11 = T4c 读回数据（feedface_deadbeef）
#   w12/w13 = T5 store PF scause(15) / stval(0x4000_9000)
#   w14/w15 = T5 fetch PF scause(12) / stval(0x4000_3000)
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|err → FAIL（err 见 ERR_*）。
#
# @spec-ref spec/design/mas_memory.md §3（MMU 页错误）、§5.9（缺陷 6）
# @spec-ref spec/design/mas_frontend.md §5.4.1（MEM 例外 × 取指异常互锁；「挂死」归因结案）
# @spec-ref spec/ip/csr.md §3.2（mstatus.MPP 复位值口径）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,  0x80002000
    .equ TOHOST,    0x80001000
    .equ ROOT_PT,   0x80009000
    .equ L1_PT,     0x8000A000
    .equ L0_PT,     0x8000B000
    .equ VA_UNMAP,  0x40008000          # 零级 index8：V=0（3 级走查最后一级失败）
    .equ VA_ALIAS,  0x40000000          # 零级 index0：4KB 叶 → PA 0x8000_3000
    .equ VA_CODE,   0x40002000          # 零级 index2：4KB 叶 → PA 0x8000_0000
    .equ VA_DEVPT,  0x00001000          # 根 index0 → 一级 PTE 落在 Device 段
    .equ VA_DEVPT2, 0x00200000          # 同上，一级 index1（第二笔独立走查）
    .equ VA_STUB,   0x40002FFC          # 代码页最后一个字（别名执行）
    .equ VA_SPF,    0x40009000          # 未映射（T5 的 store 目标）
    .equ VA_NOEXEC, 0x40003000          # 零级 index3：V=0（T5 的年轻取指）

    .equ ERR_STORE_PF, 1
    .equ ERR_FETCH_PF, 2
    .equ ERR_RESUME,   3
    .equ ERR_M_TRAP,   4
    .equ ERR_DEV_PTE,  5
    .equ ERR_OVERLAP,  6

# =============================================================================
# M 态启动
# =============================================================================
_start:
    li      tp, SIG_BASE

    la      t0, m_handler
    csrw    mtvec, t0
    la      t0, s_handler
    csrw    stvec, t0

    # ---- PMP：entry1 = TOR [0, 0xFFFF_FFFC)，RWX 全放行（S 态取指/访存/走查）----
    csrw    pmpaddr0, zero
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0xf00                    # entry0=OFF，entry1=TOR|RWX
    csrw    pmpcfg0, t0

    # ---- 页错误（12/13/15）与访问错误（1/5/7）委托到 S 态 ----
    li      t0, (1<<12)|(1<<13)|(1<<15)|(1<<1)|(1<<5)|(1<<7)
    csrw    medeleg, t0

    # ---- I-553：把「走查 PTE 所在的 Device 段」**显式**声明出来 ----------
    # `rtl/mmu/openpif_mmu_top.sv` 的 PTW-PMA 判定按 M-V3 改为「**明确命中**
    # SO=1 段」才算「该地址不能存放页表」（复位 sysmap 不覆盖 0x0100_0000，
    # 而官方用例的页表也落在段外，若把默认 Device 也算进去会把别人误伤）。
    # 这里用段 7 显式声明 PA 0x0100_0000 起 4 KB 为 IO/Device（so=1）：
    #   value = base(0x1000) << 15 | size(0) << 9 | attr(0x099 = ATTR_IO)
    li      t0, 0x08000099
    csrw    0x7cf, t0

    # ---- 页表（M 态 Bare，物理地址直接访问）----
    li      s0, ROOT_PT
    li      t0, (0x80000 << 10) | 0xcf   # index2 = 2MB 恒等大页 [0x8000_0000)
    sd      t0, 16(s0)
    li      t0, (0x8000a << 10) | 0x01   # index1 = 一级页表（非叶）
    sd      t0, 8(s0)

    li      s1, L1_PT
    li      t0, (0x8000b << 10) | 0x01   # 一级 index0 = 零级页表（非叶）
    sd      t0, 0(s1)

    li      s2, L0_PT
    li      t0, (0x80003 << 10) | 0xcf   # index0 = 4KB 叶 → PA 0x8000_3000
    sd      t0, 0(s2)
    li      t0, (0x80000 << 10) | 0xcf   # index2 = 4KB 叶 → PA 0x8000_0000（代码别名）
    sd      t0, 16(s2)
    # index3 / index8 / index9 保持 0（无效）

    # ---- root[0] = 非叶，指向 Device 段（PMA 段 1 = 0x0100_0000）的「页表」----
    # 走查第二次取 PTE 时地址落在 SO=1 段 → L1D 回 access fault（M-M-12）。
    li      t0, (0x1000 << 10) | 0x01    # PPN = 0x01000 → PA 0x0100_0000
    sd      t0, 0(s0)

    # ---- T4c 用到的物理页写初值 ----
    li      t1, 0x80003000
    li      t0, 0xfeedface               # 64 bit 常量拆两半（li 只吃 32 bit）
    slli    t0, t0, 32
    li      t2, 0xdeadbeef
    or      t0, t0, t2
    sd      t0, 0(t1)

    # ---- satp = Sv39 | 根表 PPN ----
    li      t0, 8
    slli    t0, t0, 60
    li      t1, (ROOT_PT >> 12)
    or      t0, t0, t1
    csrw    satp, t0
    sfence.vma zero, zero

    # ---- 进 S：mstatus.MPP=S（显式清/置，两家复位值口径不同）、MPIE=1 ----
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1000
    csrc    mstatus, t0                  # 清 MPP[1]
    li      t0, 0x800
    csrs    mstatus, t0                  # 置 MPP[0] → MPP = S
    li      t0, 0x80
    csrs    mstatus, t0                  # MPIE
    mret

# =============================================================================
# S 态
# =============================================================================
s_entry:
    sfence.vma zero, zero

    # ---- T1/T2：同一未映射 VA 上的 store PF → fetch PF ----
    li      s5, VA_UNMAP
    li      t0, 0x5a5a5a5a
    sd      t0, 0(s5)                    # T1：store 页错误 15
    sd      s8, 0(tp)                    # w0 = scause
    sd      s9, 8(tp)                    # w1 = stval
    la      s6, ipf_resume               # T2 的恢复点
    jalr    zero, 0(s5)                  # T2：同一 VA 取指页错误 12
ipf_resume:
    sd      s10, 16(tp)                  # w2 = scause
    sd      s11, 24(tp)                  # w3 = stval

    # ---- T3：恢复后必须继续退休指令 ----
    li      a0, 0
    addi    a0, a0, 1
    addi    a0, a0, 2
    addi    a0, a0, 3
    addi    a0, a0, 4
    sd      a0, 32(tp)                   # w4 = 10

    li      t0, 15
    bne     s8, t0, err_store_pf
    li      t0, 12
    bne     s10, t0, err_fetch_pf
    li      t0, 10
    bne     a0, t0, err_resume

    # =========================================================================
    # T4（D1）：走查的 PTE 地址落在 PMA Device 段（SO=1）
    #   错误必须是「一笔请求一次性」的响应：两笔独立走查都要被受理，之后
    #   正常翻译仍成功。旧实现（perr_pend 驻留）在这里第二笔就失败/挂死。
    # =========================================================================
    li      s4, VA_DEVPT
    ld      a0, 0(s4)                    # T4a：一级 PTE @ 0x0100_0000
    sd      s7, 40(tp)                   # w5 = scause（期望 5）
    li      t0, 5
    bne     s7, t0, err_dev_pte

    li      s4, VA_DEVPT2
    ld      a0, 0(s4)                    # T4b：一级 PTE @ 0x0100_0008
    sd      s7, 48(tp)                   # w6 = scause（期望 5）
    li      t0, 5
    bne     s7, t0, err_dev_pte

    li      s5, VA_ALIAS
    ld      a1, 0(s5)                    # T4c：正常翻译仍必须成功
    sd      a1, 56(tp)                   # w7 = PA 0x8000_3000 的内容
    li      t0, 0xfeedface
    slli    t0, t0, 32
    li      t2, 0xdeadbeef
    or      t0, t0, t2
    bne     a1, t0, err_dev_pte

    # =========================================================================
    # T5（D2 互锁）：store 页错误在 MEM 级提交时，年轻取指异常的伪指令已在飞
    #   0x4000_2FFC（代码页别名）处是一条 sd → 其下一拍取指落在未映射的
    #   0x4000_3000 → 取指 PF 伪指令进入 ID/EX；MEM 例外必须赢（cause 15），
    #   随后重新取 0x4000_3000 再报 cause 12。两次 trap 都必须进得来。
    # =========================================================================
    li      s5, VA_SPF
    li      t0, 0
    la      s6, resume_t5                # 取指异常的恢复点
    li      a0, VA_STUB
    jalr    zero, 0(a0)                  # 进入代码页别名最后一个字
resume_t5:
    sd      s8, 64(tp)                   # w8  = store PF scause（期望 15）
    sd      s9, 72(tp)                   # w9  = store PF stval（0x4000_9000）
    sd      s10, 80(tp)                  # w10 = fetch PF scause（期望 12）
    sd      s11, 88(tp)                  # w11 = fetch PF stval（0x4000_3000）
    li      t0, 15
    bne     s8, t0, err_overlap
    li      t0, VA_SPF
    bne     s9, t0, err_overlap
    li      t0, 12
    bne     s10, t0, err_overlap
    li      t0, VA_NOEXEC
    bne     s11, t0, err_overlap

    # ---- PASS ----
    # 退出前关分页：DTLB 的 PMA 属性按**页基址**取（A-230），本用例 2 MB 恒等
    # 超级页的页基址 0x8000_0000 落在 DRAM cacheable 段 ⇒ tohost 那 4 KB 会被当
    # cacheable 吞进 L1D（harness 只认 AXI 写）。Bare 下页基址就是 tohost 页本身，
    # 命中 sysmap 段 0（Device）⇒ NC 写直达 AXI。
    csrw    satp, zero
    sfence.vma zero, zero
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:
    j       1b

# =============================================================================
# 错误出口
# =============================================================================
    .balign 4
err_store_pf:
    li      a0, ERR_STORE_PF
    j       err_exit
err_fetch_pf:
    li      a0, ERR_FETCH_PF
    j       err_exit
err_resume:
    li      a0, ERR_RESUME
    j       err_exit
err_dev_pte:
    li      a0, ERR_DEV_PTE
    j       err_exit
err_overlap:
    li      a0, ERR_OVERLAP
    j       err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    # 退出前关分页：DTLB 的 PMA 属性按**页基址**取（A-230），本用例 2 MB 恒等
    # 超级页的页基址 0x8000_0000 落在 DRAM cacheable 段 ⇒ tohost 那 4 KB 会被当
    # cacheable 吞进 L1D（harness 只认 AXI 写）。Bare 下页基址就是 tohost 页本身，
    # 命中 sysmap 段 0（Device）⇒ NC 写直达 AXI。
    csrw    satp, zero
    sfence.vma zero, zero
    li      t0, TOHOST
    sd      a0, 0(t0)
2:
    j       2b

# =============================================================================
# 陷阱入口
# =============================================================================
    .balign 4
m_handler:                               # 本用例不应进入 M（12/13/15/1/5/7 已委托）
    li      a0, ERR_M_TRAP
    j       err_exit

    .balign 4
s_handler:
    csrr    t5, scause
    csrr    t6, sepc
    csrr    t4, stval
    li      t0, 12
    beq     t5, t0, s_ipf
    # ---- 数据侧页错误 / 访问错误：记录 + 跳过出错指令 ----
    mv      s7, t5
    mv      s8, t5
    mv      s9, t4
    addi    t6, t6, 4
    csrw    sepc, t6
    sret
s_ipf:
    # ---- 取指页错误：记录 + 回到 s6 给出的恢复点 ----
    mv      s10, t5
    mv      s11, t4
    csrw    sepc, s6
    sret

# =============================================================================
# T5 的 stub：代码页（VA 0x4000_2000 → PA 0x8000_0000）的最后一个字。
# 执行后 pc+4 = VA 0x4000_3000（未映射）→ 取指页错误。
# =============================================================================
    .org 0xFFC
stub:
    sd      t0, 0(s5)
