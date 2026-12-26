#=============================================================================
# m3_xt.S —— OPENPIF M3 厂商（XThead）扩展定向用例（26 条 + 门控）
#
# 目的（M3 出口判据 3：门控关闭时非法指令、开启时功能正确）：
#   1) 门控关闭（mxstatus.CUSTISAEE=0，复位值）：**全部 26 条**逐条执行，
#      每条都必须 cause=2 且 mtval=该指令原始编码，且不写目的寄存器；
#   2) 门控开启（csrs mxstatus, 1<<22）：读回 mxstatus 校验位值，然后按族做
#      典型值与边界值的功能测试（位操作 8 / 索引访存 11 / Cache 7）；
#   3) 索引寻址地址语义 addr = rs1 + (rs2 << imm2)：imm2 = 0/1/2/3 全覆盖；
#   4) Cache 维护类在 M 态是架构可见 no-op；在 U 态必须非法（R3S1 §18.4）；
#   5) 门控动态可关：中途 csrc 关闭后同一条 th.rev 再次非法，重新打开后恢复。
#
# 执行方式（门控关闭段）：把待测指令装进 .data 里的可执行缓冲 xtbuf，用
# jalr 跳进去执行；陷阱处理程序把 mepc 改成「恢复点」（s3）后返回，因此
# 每条非法指令只影响自己。这样 26 条指令共用一份循环，表 xt_sweep 是唯一
# 清单（新增指令只改表，不改流程）。
#
# 失败出口（abort）：sweep 段结束后 s3 立即改指 abort（写 tohost = 0xDEAD +
# 自旋）；此后任何**非预期** trap 都变成一次干净 FAIL，绝不 hang。每段临时
# 恢复点（U 态段、门控动态关闭段）用完后同样重置为 abort。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS）
#
# signature 期望（golden 由 ISS 生成 expected.txt，RTL 逐字比对）：
#   w0  门控关闭段 trap 次数（26）                    —— 26 条全部非法
#   w1  门控关闭段不匹配位图（0；bit i = 第 i 条 cause/mtval 不符）
#   w2  门控关闭段目的寄存器未被写（1 = x5 仍为哨兵值）
#   w3  门控开启后 mxstatus 读回（0x600000 = MM|CUSTISAEE，A-31 位号推定）
#   w4  位操作 8 条的 rotate-xor 校验和（典型值）
#   w5  边界值打包：ff0(全1)=64 | ff1(全0)<<8 | tst(bit63)<<16 | ext(hi<lo)非零<<24
#   w6  索引 load 7 条 + imm2 边界的校验和（含符号/零扩展差异）
#   w7  索引 store 4 条写回后回读的校验和
#   w8  U 态 Cache 指令：trap 次数差(1) | mcause(2)<<8
#   w9  门控关闭复核：trap 次数差(1) | mcause(2)<<8 | 重新打开后 trap 数<<16
#   w10 全程 trap 总数（26 + 1 + 1 = 28）
#   w11..w15  未使用（保持 0）
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的 `riscv64-unknown-elf-gcc`）+ 本仓 ISS）：
#   cd verification/testcases/directed/m3_xt && ./build.sh
#
# @spec-ref: spec/ip/isa.md#1.3（厂商位操作/访存）
# @spec-ref: spec/design/iss_matrix_isa.md §2.11–§2.12（XTheadBb/Bs/MemIdx/Cmo）
# @spec-ref: spec/ip/exceptions.md#1.3（cause 2）、#2.5（mtval = 指令编码）
# @spec-ref: spec/design/assumptions.md#A-31（CUSTISAEE 位号 22 推定）
# @spec-ref: 设计计划文档 m3（未随仓分发，出口判据 3）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    # ── 厂商扩展编码宏（Match/Mask 见 rtl/core/pkg/openpif_core_defs_pkg.sv
    #    的 openpif_xt_decode 与 models/iss/internal/cpu/exec_cust_ext.go，三处必须同源）──
    # 宏参数一律用**寄存器号数字**（GNU as 不能把 x11 当立即数做位运算）。

    # 位操作 R 型：funct3=1，funct7 = bits31:25
    .macro TH_R funct3, rd, rs1, rs2, funct7
    .word (0x0b | ((\rd) << 7) | ((\funct3) << 12) | ((\rs1) << 15) | \
           ((\rs2) << 20) | ((\funct7) << 25))
    .endm

    # th.ext / th.extu：imm1 = bits31:26（高位），imm2 = bits25:20（低位）
    .macro TH_EXT  rd, rs1, hi, lo
    .word (0x0b | ((\rd) << 7) | (2 << 12) | ((\rs1) << 15) | \
           ((\lo) << 20) | ((\hi) << 26))
    .endm
    .macro TH_EXTU rd, rs1, hi, lo
    .word (0x0b | ((\rd) << 7) | (3 << 12) | ((\rs1) << 15) | \
           ((\lo) << 20) | ((\hi) << 26))
    .endm

    .macro TH_FF0    rd, rs1
    TH_R 1, \rd, \rs1, 0, 0x42
    .endm
    .macro TH_FF1    rd, rs1
    TH_R 1, \rd, \rs1, 0, 0x43
    .endm
    .macro TH_REV    rd, rs1
    TH_R 1, \rd, \rs1, 0, 0x41
    .endm
    .macro TH_REVW   rd, rs1
    TH_R 1, \rd, \rs1, 0, 0x48
    .endm
    .macro TH_TSTNBZ rd, rs1
    TH_R 1, \rd, \rs1, 0, 0x40
    .endm

    # th.tst：funct6 = bits31:26 = 0x22，被测位号 imm6 = bits25:20
    .macro TH_TST rd, rs1, bit
    .word (0x0b | ((\rd) << 7) | (1 << 12) | ((\rs1) << 15) | \
           ((\bit) << 20) | (0x22 << 26))
    .endm

    # XTheadMemIdx：funct3=4(load)/5(store)，top5 = bits31:27 选宽度/符号，
    # imm2 = bits26:25 是移位量，addr = rs1 + (rs2 << imm2)
    .macro TH_IDX funct3, top5, rd, rs1, rs2, imm2
    .word (0x0b | ((\rd) << 7) | ((\funct3) << 12) | ((\rs1) << 15) | \
           ((\rs2) << 20) | ((\imm2) << 25) | ((\top5) << 27))
    .endm

    # top5 编码（load 与 store 共用宽度/符号选择位）
    .equ LRB,  0x00
    .equ LRH,  0x04
    .equ LRW,  0x08
    .equ LRD,  0x0c
    .equ LRBU, 0x10
    .equ LRHU, 0x14
    .equ LRWU, 0x18
    .equ SRB,  0x00
    .equ SRH,  0x04
    .equ SRW,  0x08
    .equ SRD,  0x0c

    # XTheadCmo：funct3=0，bits31:20 选操作；rd 必须为 0（与 ISS 掩码一致）
    .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
    .endm
    .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
    .endm

    # 校验和折叠：acc = ror(acc, 5) ^ val（两个固定暂存 x14/x15）
    .macro FOLD acc, val
    slli x14, \acc, 5
    srli x15, \acc, 59
    or   x14, x14, x15
    xor  \acc, x14, \val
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
    li      s8, 0                   # 门控关闭段不匹配位图
    li      s9, 0                   # 位操作校验和
    li      s10, 0                  # 索引 load 校验和
    li      s11, 0                  # 索引 store 校验和
    la      s4, xtbuf               # 可执行缓冲
    li      x5, 0x1122334455667788  # 目的寄存器哨兵（同时是后面 store 的数据）

    # ---------------------------------------------------------------------
    # 1) 门控关闭（复位值）→ 26 条逐条非法
    #    每条：装进 xtbuf → jalr 执行 → 陷阱处理后核对 cause/mtval
    # ---------------------------------------------------------------------
    la      s5, xt_sweep
    la      x6, xt_sweep_end
    sub     s6, x6, s5
    srli    s6, s6, 2               # 条目数（自动跟随表长度）
    li      s7, 0                   # 索引
sweep_loop:
    lwu     x6, 0(s5)               # 取编码（零扩展；mtval 是 32 bit 零扩展值）
    sw      x6, 0(s4)               # 装入缓冲
    fence.i
    la      s3, sweep_resume        # 陷阱恢复点
    jalr    ra, 0(s4)               # 执行待测指令（门控关闭 → 非法）
sweep_resume:
    li      x7, 2
    bne     s1, x7, sweep_bad       # mcause != 2
    bne     s2, x6, sweep_bad       # mtval != 指令编码
    j       sweep_next
sweep_bad:
    li      x7, 1
    sll     x7, x7, s7
    or      s8, s8, x7
sweep_next:
    addi    s5, s5, 4
    addi    s7, s7, 1
    blt     s7, s6, sweep_loop

    # sweep 段结束：恢复点改用 abort。此后任何**非预期** trap（门控/译码回归等）
    # 都不会再跳回 sweep 内永不自增出界，而是一次干净的 FAIL（见 abort）。
    la      s3, abort

    sd      s0, 0(tp)               # w0 = 26
    sd      s8, 8(tp)               # w1 = 0
    li      x14, 0x1122334455667788
    sub     x15, x5, x14
    sltiu   x15, x15, 1             # 1 = 哨兵未被改写
    sd      x15, 16(tp)             # w2 = 1

    # ---------------------------------------------------------------------
    # 2) 打开门控：csrs mxstatus, 1<<22（A-31 位号推定）
    # ---------------------------------------------------------------------
    li      x14, 0x400000
    csrs    mxstatus, x14
    csrr    x15, mxstatus
    sd      x15, 24(tp)             # w3（MM 复位 1 + CUSTISAEE = 0x600000）

    # ---------------------------------------------------------------------
    # 3) 位操作：典型值（x11 = 0x0123456789ABCDEF）
    # ---------------------------------------------------------------------
    li      x11, 0x0123456789ABCDEF
    TH_EXT   5, 11, 31, 12          # th.ext  t0, a1, 31, 12 → 0x1234
    FOLD    s9, x5
    TH_EXTU  5, 11, 63, 56          # th.extu t0, a1, 63, 56 → 0x01
    FOLD    s9, x5
    TH_EXT   5, 11, 19, 44          # hi<lo：空位段 → 0（与 ISS 一致）
    FOLD    s9, x5
    TH_FF0   5, 11                  # 前导 1：bit63=0 → 0
    FOLD    s9, x5
    TH_FF1   5, 11                  # 前导 0：bit63=0 → 1
    FOLD    s9, x5
    TH_REV   5, 11                  # 0xEFCDAB8967452301
    FOLD    s9, x5
    TH_REVW  5, 11                  # 低 32 bit 反转 + 符号扩展
    FOLD    s9, x5
    TH_TST   5, 11, 40              # bit40 = 0x67 的 bit0 = 1
    FOLD    s9, x5
    TH_TSTNBZ 5, 11                 # 逐字节零测试
    FOLD    s9, x5
    sd      s9, 32(tp)              # w4

    # ---------------------------------------------------------------------
    # 4) 边界值打包（w5）
    # ---------------------------------------------------------------------
    li      x11, -1                 # 全 1
    TH_FF0  5, 11                   # → 64
    andi    x16, x5, 0xff
    li      x11, 0
    TH_FF1  5, 11                   # → 64
    andi    x17, x5, 0xff
    slli    x17, x17, 8
    or      x16, x16, x17           # 0x4040
    li      x11, 1
    slli    x11, x11, 63            # 1<<63
    TH_TST  5, 11, 63               # → 1
    andi    x17, x5, 0xff
    slli    x17, x17, 16
    or      x16, x16, x17           # | 0x1_0000
    li      x11, -1
    TH_EXT  5, 11, 3, 9             # hi<lo → 0
    sltu    x17, zero, x5           # 结果非零 → 1（期望 0）
    slli    x17, x17, 24
    or      x16, x16, x17
    sd      x16, 40(tp)             # w5 = 0x00014040

    # ---------------------------------------------------------------------
    # 5) 索引寻址 load：宽度/符号 + imm2 = 0..3
    #    xtdata = 80 7F FF 01 00 00 00 80 | 88 77 66 55 44 33 22 11
    # ---------------------------------------------------------------------
    la      x28, xtdata
    li      x29, 1                  # 索引寄存器（1 << imm2）
    TH_IDX  4, LRB,  5, 28, 29, 0   # base+1  = 0x7F → 127
    FOLD    s10, x5
    TH_IDX  4, LRBU, 5, 28, 29, 0   # base+1  = 0x7F → 127（零扩展）
    FOLD    s10, x5
    TH_IDX  4, LRH,  5, 28, 29, 1   # base+2  = 0x01FF → 511
    FOLD    s10, x5
    TH_IDX  4, LRHU, 5, 28, 29, 1
    FOLD    s10, x5
    TH_IDX  4, LRW,  5, 28, 29, 2   # base+4  = 0x80000000 → sext
    FOLD    s10, x5
    TH_IDX  4, LRWU, 5, 28, 29, 2   # base+4  = 0x80000000 → zext
    FOLD    s10, x5
    TH_IDX  4, LRD,  5, 28, 29, 3   # base+8  = 0x1122334455667788
    FOLD    s10, x5
    TH_IDX  4, LRB,  5, 28, 0,  0   # base+0  = 0x80 → -128（rs2=0、imm2=0）
    FOLD    s10, x5
    sd      s10, 48(tp)             # w6

    # ---------------------------------------------------------------------
    # 6) 索引寻址 store：被存值在 rd 槽位（x5），写完回读校验
    # ---------------------------------------------------------------------
    li      x5, 0x1122334455667788
    TH_IDX  5, SRB, 5, 28, 29, 0    # base+1 = 0x88
    TH_IDX  5, SRH, 5, 28, 29, 1    # base+2 = 0x7788
    TH_IDX  5, SRW, 5, 28, 29, 2    # base+4 = 0x55667788
    TH_IDX  5, SRD, 5, 28, 29, 3    # base+8 = 0x1122334455667788
    lbu     x16, 0(x28)
    FOLD    s11, x16                # base+0 未被写 → 0x80
    lbu     x16, 1(x28)
    FOLD    s11, x16                # 0x88（srb 只写 1 字节）
    lhu     x16, 2(x28)
    FOLD    s11, x16                # 0x7788（srh 2 字节）
    lwu     x16, 4(x28)
    FOLD    s11, x16                # 0x55667788（srw 4 字节）
    ld      x16, 8(x28)
    FOLD    s11, x16                # 0x1122334455667788（srd 8 字节）
    sd      s11, 56(tp)             # w7

    # ---------------------------------------------------------------------
    # 7) Cache 维护 7 条：M 态全部是架构可见 no-op
    # ---------------------------------------------------------------------
    mv      x6, s0
    TH_CMO      0x010               # th.icache.iall
    TH_CMO_RS1  0x030, 28           # th.icache.iva
    TH_CMO      0x003               # th.dcache.ciall
    TH_CMO_RS1  0x027, 28           # th.dcache.civa
    TH_CMO_RS1  0x02b, 28           # th.dcache.cipa
    TH_CMO_RS1  0x028, 28           # th.dcache.cpal1
    TH_CMO_RS1  0x024, 28           # th.dcache.cval1
    sub     x17, s0, x6             # 期望 0（无 trap）

    # ---------------------------------------------------------------------
    # 8) U 态执行 Cache 指令 → 非法（R3S1 §18.4）
    #    先按 R3S1 §6.4 配 PMP entry1 = TOR|RWX 覆盖全地址空间：无匹配表项时
    #    S/U 访问一律拒绝，ISS 侧带 PMP 模型（RTL 侧 M2/M3 只存储不鉴权），
    #    不配这段 ISS 会在取指阶段就报 cause 1，两侧无法对拍。
    #    MPP=U 后 mret 进入 u_code；陷阱处理程序把 mepc 改回 s3 并恢复 MPP=M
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
    TH_CMO_RS1 0x027, 28            # U 态 th.dcache.civa → cause 2
    ecall                           # 不应到达（若到达也仍能回 M）
m_after_u:
    sub     x17, s0, x6             # 期望 1
    andi    x17, x17, 0xff
    andi    x16, s1, 0xff           # 期望 mcause = 2
    slli    x16, x16, 8
    or      x16, x16, x17
    sd      x16, 64(tp)             # w8 = 0x0201

    la      s3, abort               # U 态段结束：之后的非预期 trap 一律走 abort

    # ---------------------------------------------------------------------
    # 9) 门控动态关闭 → 同一条 th.rev 再次非法；重新打开后恢复
    # ---------------------------------------------------------------------
    mv      x6, s0
    li      x14, 0x400000
    csrc    mxstatus, x14
    la      s3, gate_off_resume
    TH_REV  5, 11                   # 门控关闭 → 非法
gate_off_resume:
    sub     x17, s0, x6             # 期望 1
    andi    x17, x17, 0xff
    andi    x16, s1, 0xff           # 期望 2
    slli    x16, x16, 8
    or      x16, x16, x17
    mv      x6, s0
    li      x14, 0x400000
    csrs    mxstatus, x14           # 重新打开
    la      s3, abort               # 门控段结束：之后若再 trap 走 abort，不再回跳本段
    TH_REV  5, 11                   # 合法执行（无 trap）
    sub     x17, s0, x6             # 期望 0
    andi    x17, x17, 0xff
    slli    x17, x17, 16
    or      x16, x16, x17
    sd      x16, 72(tp)             # w9 = 0x000201

    sd      s0, 80(tp)              # w10 = 28（26 + U 态 1 + 门控关闭 1）

    # ---- 完成：tohost ← 1 ----
    li      x14, TOHOST
    li      x15, 1
    sd      x15, 0(x14)
done:
    j       done

# ---------------------------------------------------------------------------
# 失败出口（abort）：主流程把 s3 指向这里，任何**非预期** trap 都会落到此处。
#   写 tohost = 0xDEAD 后自旋 —— harness 判定 tohost != 1 → FAIL（FAILCODE
#   0xdead）并结束仿真；ISS 侧同样在看到 tohost 后停机。因此失败永远是
#   **有限拍内的干净 FAIL**，绝不表现为 hang（2026-11-13 的 5.9 GB trace 事故
#   形态就是缺这个出口：s3 过期 → trap 绕回 sweep → 永不自增出界）。
# ---------------------------------------------------------------------------
abort:
    li      x14, TOHOST
    li      x15, 0xDEAD
    sd      x15, 0(x14)
abort_spin:
    j       abort_spin

# ---------------------------------------------------------------------------
# M 态 trap handler：记录现场 → 计数 → 跳到主流程预设的恢复点（s3）
#   恢复点由 s3 提供（而不是 mepc+4），因为门控关闭段执行的是 xtbuf 里的
#   单条指令，mepc+4 会落在缓冲区的垃圾数据上。
#   MPP 强制设为 M：U 态陷阱返回后必须回到 M（否则会重新进 U 态）。
#   本处理程序只使用 x14/x15（FOLD 的暂存），不得改动 x6/x7 等主流程活值。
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
# 数据：门控关闭段的指令表、可执行缓冲、索引访存数据
#=============================================================================
    .section .data
    .balign 8

# 门控关闭段清单（26 条；rd 一律取 x5，Cache 类按编码要求 rd=0）
xt_sweep:
    TH_EXT   5, 11, 7, 4            # th.ext
    TH_EXTU  5, 11, 7, 4            # th.extu
    TH_FF0   5, 11                  # th.ff0
    TH_FF1   5, 11                  # th.ff1
    TH_REV   5, 11                  # th.rev
    TH_REVW  5, 11                  # th.revw
    TH_TST   5, 11, 8               # th.tst
    TH_TSTNBZ 5, 11                 # th.tstnbz
    TH_IDX   4, LRB,  5, 11, 12, 2  # th.lrb
    TH_IDX   4, LRH,  5, 11, 12, 2  # th.lrh
    TH_IDX   4, LRW,  5, 11, 12, 2  # th.lrw
    TH_IDX   4, LRD,  5, 11, 12, 2  # th.lrd
    TH_IDX   4, LRBU, 5, 11, 12, 2  # th.lrbu
    TH_IDX   4, LRHU, 5, 11, 12, 2  # th.lrhu
    TH_IDX   4, LRWU, 5, 11, 12, 2  # th.lrwu
    TH_IDX   5, SRB,  5, 11, 12, 2  # th.srb
    TH_IDX   5, SRH,  5, 11, 12, 2  # th.srh
    TH_IDX   5, SRW,  5, 11, 12, 2  # th.srw
    TH_IDX   5, SRD,  5, 11, 12, 2  # th.srd
    TH_CMO      0x010               # th.icache.iall
    TH_CMO_RS1  0x030, 11           # th.icache.iva
    TH_CMO      0x003               # th.dcache.ciall
    TH_CMO_RS1  0x027, 11           # th.dcache.civa
    TH_CMO_RS1  0x02b, 11           # th.dcache.cipa
    TH_CMO_RS1  0x028, 11           # th.dcache.cpal1
    TH_CMO_RS1  0x024, 11           # th.dcache.cval1
xt_sweep_end:

    .balign 8
xtbuf:
    .word   0, 0                    # 装一条指令执行（另一字做间隔）

xtdata:
    .byte 0x80, 0x7F, 0xFF, 0x01, 0x00, 0x00, 0x00, 0x80
    .byte 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11
