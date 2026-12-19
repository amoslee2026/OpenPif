#=============================================================================
# m3_xt_arith.S —— OPENPIF XTheadMac（乘累加）定向用例
#
# 指令族（thead-extension-spec 第 12 章 = R3S1 §18.3 同名条目；
# 编码取证 binutils include/opcode/riscv-opc.h 的 MATCH_TH_MULA/MULS/
# MULAW/MULSW/MULAH/MULSH，掩码 0xfe00_707f）：
#   th.mula  rd, rs1, rs2   rd = rd + (rs1 × rs2)[63:0]
#   th.muls  rd, rs1, rs2   rd = rd - (rs1 × rs2)[63:0]
#   th.mulaw rd, rs1, rs2   操作数 sext.w，结果 sext.w(rd ± M)
#   th.mulsw rd, rs1, rs2   同上（减）
#   th.mulah rd, rs1, rs2   操作数 sext.h，结果 sext.w(rd ± M)
#   th.mulsh rd, rs1, rs2   同上（减）
#
# 覆盖点：
#   1) 门控关闭（mxstatus.CUSTISAEE=0，复位值）：6 条逐条 → 非法指令
#      （cause 2，mtval = 原始编码），且**不改 rd**（rd 同时是累积源，写错就丢数据）。
#   2) 门控打开后 6 条的正常语义：典型值/回绕/负数/宽度截断各一组，逐条比对。
#   3) **rd 是累积源**：同一 rd 上连续 3 次 mula 等价于 rd + 3×M（若实现把 rd
#      当普通目的寄存器覆盖写，位图立即置位）。
#   4) U 态可执行（R3S1 §18.4 的「执行权限」一栏对 XTheadMac 是「所有特权级」；
#      与 Cache 维护类的 M/S 限制不同）——本段验证 U 态 mula 不退化为非法指令。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS；任何非预期 trap 写 0xDEAD）
#
# signature（golden 由 ISS 生成，expected.txt）：
#   w0  数据校验错误位图（0 = 全过；bit i = 第 i 项失败）
#   w1  折叠校验和（全部结果值的 ror5-xor）
#   w2  全程 trap 总数（6 门控关闭 + 1 U 态/门控关闭对照）
#   w3  mxstatus 读回（0x408000 = MM(bit15)|CUSTISAEE(bit22)）
#   w4  最近一次 mcause
#   w5  门控关闭 sweep 的失败位图（0 = 6 条全部按 cause2/mtval 对齐且 rd 未变）
#   w6  门控关闭 sweep 的 trap 计数（6）
#   w7..w15  未使用（0）
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的
# riscv64-unknown-elf-gcc）+ 本仓 ISS）：
#   cd verification/testcases/directed/m3_xt_arith && ./build.sh
#
# @spec-ref: spec/ip/isa.md#2.9（XTheadMac 六条：编码表与 as-built）
# @spec-ref: thead-extension-spec §12.1（th.mula/mulah/mulaw/muls/mulsh/mulsw）
# @spec-ref: binutils include/opcode/riscv-opc.h（MATCH_TH_MULA 等）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ MX_MM,    0x8000          # mxstatus.MM（bit15，双图定案）
    .equ MX_XT,    0x400000        # mxstatus.CUSTISAEE（bit22，A-31 推定）

    # --------------------------------------------------------------------
    # XTheadMac 编码：custom-0（0x0b）、funct3=001、bits31:25 = 操作号。
    #   与 rtl/core/pkg/openpif_core_defs_pkg.sv::openpif_xt_decode、
    #   models/iss/internal/cpu/exec_cust_ext.go 的条目三处同源（掩码 0xfe00_707f）。
    # --------------------------------------------------------------------
    .macro TH_MAC funct7, rd, rs1, rs2
    .word (0x0b | ((\rd) << 7) | (1 << 12) | ((\rs1) << 15) | \
           ((\rs2) << 20) | ((\funct7) << 25))
    .endm

    .equ M_MULA,  0x10
    .equ M_MULS,  0x11
    .equ M_MULAW, 0x12
    .equ M_MULSW, 0x13
    .equ M_MULAH, 0x14
    .equ M_MULSH, 0x15

    # XTheadCondMov（2026-11-13）：custom-0、funct3=001、bits31:25 = 0100000(mveqz)
    # / 0100001(mvnez)。编码由 厂商 A binutils 2.35 汇编 + objdump 双向取证：
    #   mveqz x7,x6,x3 = 0x4033138b、mvnez x7,x6,x3 = 0x4233138b
    .macro TH_MVEQZ rd, rs1, rs2
    .word (0x4000100b | (\rs2 << 20) | (\rs1 << 15) | (\rd << 7))
    .endm
    .macro TH_MVNEZ rd, rs1, rs2
    .word (0x4200100b | (\rs2 << 20) | (\rs1 << 15) | (\rd << 7))
    .endm

    # XTheadBa th.addsl rd, rs1, rs2, imm2：custom-0、funct3=001、bits31:27=00000、
    # imm2 = bits26:25。编码取证：§5.1.1 位图 + `addsl t5,t1,t5,2` = 0x05e3_1f0b
    # （coremark 的失败现场）→ 本宏 (imm2=2, rs2=5, rs1=6, rd=30) 生成同一字。
    # XTheadBb 循环右移：srri = bits31:26 000100 + imm6(bits25:20) + funct3 001；
    #   srriw = bits31:26 000101 + bit25=0 + imm5(bits24:20) + funct3 001。
    #   取证：srri x7,x6,13 = 0x10d3138b、srriw x7,x6,13 = 0x14d3138b。
    .macro TH_SRRI rd, rs1, imm6
    .word (0x1000100b | ((\imm6) << 20) | ((\rs1) << 15) | ((\rd) << 7))
    .endm
    .macro TH_SRRIW rd, rs1, imm5
    .word (0x1400100b | ((\imm5) << 20) | ((\rs1) << 15) | ((\rd) << 7))
    .endm

    .macro TH_ADDSL rd, rs1, rs2, imm2
    .word (0x0000100b | (\imm2 << 25) | (\rs2 << 20) | (\rs1 << 15) | (\rd << 7))
    .endm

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
    # 1) 门控关闭：6 条逐条非法（且 rd 不被改）
    #    每条前把 rd（x10）预置成哨兵值，trap 返回后核对「rd 未变 + cause=2 +
    #    mtval=原始编码」。
    # ---------------------------------------------------------------------
    li      x14, 1
    li      x15, 2
    li      x11, 0x5A5A
    li      s6, 0                   # 门控关闭 sweep 的失败位图
    li      s7, 0                   # 该 sweep 的 trap 计数

    .macro GATE_CASE funct7, idx
    li      x10, 0x1234             # 哨兵（rd 同时是累积源）
    la      s3, 1f
    mv      x6, s0
    TH_MAC  \funct7, 10, 11, 10     # rd=x10, rs1=x11, rs2=x10
1:
    sub     x15, s0, x6
    beq     x15, x13, 2f            # x13 在下面装载成 1
    li      x15, (1 << \idx)
    or      s6, s6, x15
2:
    li      x15, 0x1234
    beq     x10, x15, 3f
    li      x15, (1 << (\idx + 8))  # 高 8 位：rd 被改写
    or      s6, s6, x15
3:
    .endm

    li      x13, 1
    GATE_CASE M_MULA,  0
    GATE_CASE M_MULS,  1
    GATE_CASE M_MULAW, 2
    GATE_CASE M_MULSW, 3
    GATE_CASE M_MULAH, 4
    GATE_CASE M_MULSH, 5
    sd      s6, 40(tp)              # w5 = 0
    sd      s0, 48(tp)              # w6 = 6
    la      s3, abort

    # ---------------------------------------------------------------------
    # 2) 打开厂商门控
    # ---------------------------------------------------------------------
    li      x14, MX_XT
    csrs    mxstatus, x14
    csrr    x15, mxstatus
    sd      x15, 24(tp)             # w3 = 0x408000（MM|CUSTISAEE）

    # ---------------------------------------------------------------------
    # 3) 6 条的正常语义（每条一组典型值 + 一组边界）
    # ---------------------------------------------------------------------
    # th.mula：100 + 7*9 = 163
    li      x10, 100
    li      x11, 7
    li      x12, 9
    TH_MAC  M_MULA, 10, 11, 12
    CHK     x10, 163, 0
    FOLD    s5, x10
    # th.mula 回绕：0xFFFF_FFFF_FFFF_FFFF + 2*1 = 1
    li      x10, -1
    li      x11, 2
    li      x12, 1
    TH_MAC  M_MULA, 10, 11, 12
    CHK     x10, 1, 1
    FOLD    s5, x10
    # th.muls：100 - 7*9 = 37
    li      x10, 100
    li      x11, 7
    li      x12, 9
    TH_MAC  M_MULS, 10, 11, 12
    CHK     x10, 37, 2
    FOLD    s5, x10
    # th.muls 负数结果：0 - 2*3 = -6
    li      x10, 0
    li      x11, 2
    li      x12, 3
    TH_MAC  M_MULS, 10, 11, 12
    CHK     x10, -6, 3
    FOLD    s5, x10
    # th.mulaw：累积源只取低 32 位，结果 sext.w → (0x1_0000_0000)*3*4 = 12
    li      x10, 0x100000000
    li      x11, 3
    li      x12, 4
    TH_MAC  M_MULAW, 10, 11, 12
    CHK     x10, 12, 4
    FOLD    s5, x10
    # th.mulaw 负积符号扩展：0 + (-1)*2 = -2
    li      x10, 0
    li      x11, -1
    li      x12, 2
    TH_MAC  M_MULAW, 10, 11, 12
    CHK     x10, -2, 5
    FOLD    s5, x10
    # th.mulsw：100 - 3*4 = 88
    li      x10, 100
    li      x11, 3
    li      x12, 4
    TH_MAC  M_MULSW, 10, 11, 12
    CHK     x10, 88, 6
    FOLD    s5, x10
    # th.mulsw 负积：100 - (-2)*3 = 106
    li      x10, 100
    li      x11, -2
    li      x12, 3
    TH_MAC  M_MULSW, 10, 11, 12
    CHK     x10, 106, 7
    FOLD    s5, x10
    # th.mulah：只看低 16 位：1 + 3*4 = 13
    li      x10, 1
    li      x11, 0x10003
    li      x12, 4
    TH_MAC  M_MULAH, 10, 11, 12
    CHK     x10, 13, 8
    FOLD    s5, x10
    # th.mulah 负半字：0 + (-1)*2 = -2
    li      x10, 0
    li      x11, 0xFFFF
    li      x12, 2
    TH_MAC  M_MULAH, 10, 11, 12
    CHK     x10, -2, 9
    FOLD    s5, x10
    # th.mulsh：20 - 3*4 = 8
    li      x10, 20
    li      x11, 3
    li      x12, 4
    TH_MAC  M_MULSH, 10, 11, 12
    CHK     x10, 8, 10
    FOLD    s5, x10

    # ---------------------------------------------------------------------
    # 4) rd 是累积源：连续 3 次 mula 等价于 rd + 3×M（位 11）
    # ---------------------------------------------------------------------
    li      x10, 1000
    li      x11, 6
    li      x12, 7
    TH_MAC  M_MULA, 10, 11, 12
    TH_MAC  M_MULA, 10, 11, 12
    TH_MAC  M_MULA, 10, 11, 12
    CHK     x10, 1126, 11           # 1000 + 3*42
    FOLD    s5, x10

    # ---------------------------------------------------------------------
    # 5) U 态可执行（XTheadMac 对所有特权级开放）
    #    PMP entry1 = TOR|RWX 覆盖全地址空间（与 m3_cmo/m3_xt 的 U 态段同款）。
    # ---------------------------------------------------------------------
    li      x14, 0
    csrw    pmpaddr0, x14
    li      x14, 0x3fffffff
    csrw    pmpaddr1, x14
    li      x14, 0xf00
    csrw    pmpcfg0, x14

    mv      x6, s0
    la      x14, u_code
    csrw    mepc, x14
    la      s3, m_after_u
    li      x15, 0x1800
    csrc    mstatus, x15            # MPP = 00（U）
    mret
u_code:
    li      x10, 5
    li      x11, 6
    li      x12, 7
    TH_MAC  M_MULA, 10, 11, 12      # U 态：必须正常执行（5 + 42 = 47）
    ecall                           # 回到 M
m_after_u:
    CHK     x10, 47, 12
    FOLD    s5, x10
    sub     x15, s0, x6
    CHK     x15, 1, 13              # 只有 ecall 这 1 次 trap
    la      s3, abort

    # ---------------------------------------------------------------------
    # 5b) XTheadCondMov：mveqz / mvnez（规范 Operation 逐条）
    #   语义（thead-extension-spec §8.1.1/§8.1.2）：
    #     mveqz rd,rs1,rs2 : rs2 == 0 → rd := rs1；**否则 rd 不变**
    #     mvnez rd,rs1,rs2 : rs2 != 0 → rd := rs1；**否则 rd 不变**
    #   「否则不变」是本用例的关键判据：若实现误写成「否则写 0」，位 14/16 会置位。
    #   （厂商标定用例 C906_THEAD_ISA_EXTENSION.s 的 mveqz/mvnez 段即按此断言。）
    # ---------------------------------------------------------------------
    mv      x6, s0                  # trap 基线
    li      x10, 0xaaaa0000aaaa0000 # rd 哨兵 A
    li      x11, 0x1111222233334444 # rs1（被搬的值）
    li      x12, 0                  # rs2 = 0
    TH_MVEQZ 10, 11, 12             # rs2==0 → rd = rs1
    CHK     x10, 0x1111222233334444, 14
    FOLD    s5, x10

    li      x10, 0xbbbb0000bbbb0000 # rd 哨兵 B
    li      x12, 0xabcd             # rs2 != 0
    TH_MVEQZ 10, 11, 12             # cond 不成立 → rd **不变**
    CHK     x10, 0xbbbb0000bbbb0000, 15
    FOLD    s5, x10

    li      x10, 0xcccc0000cccc0000 # rd 哨兵 C
    li      x12, 1                  # rs2 != 0
    TH_MVNEZ 10, 11, 12             # rs2!=0 → rd = rs1
    CHK     x10, 0x1111222233334444, 16
    FOLD    s5, x10

    li      x10, 0xdddd0000dddd0000 # rd 哨兵 D
    TH_MVNEZ 10, 11, 12
    li      x12, 0                  # rs2 = 0
    TH_MVNEZ 10, 11, 12             # cond 不成立 → rd **不变**
    CHK     x10, 0xdddd0000dddd0000, 17
    FOLD    s5, x10

    # rd == rs2 的常见 gcc 形态：mvnez x10, x11, x10（先取条件再写回）
    li      x10, 0x55               # rs2 = rd = 非 0
    TH_MVNEZ 10, 11, 10
    CHK     x10, 0x1111222233334444, 18
    FOLD    s5, x10

    sub     x15, s0, x6             # 该段期望 0 次 trap
    CHK     x15, 0, 19
    la      s3, abort

    # ---------------------------------------------------------------------
    # 5c) XTheadBa：th.addsl rd = rs1 + (rs2 << imm2)（§5.1.1）
    #   imm2 ∈ {0,1,2,3} 全测；正/负操作数（64 位算术自然回绕）；
    #   `rd == rs1` 与 `rd == rs2` 两种同寄存器形态（规范允许，先取源再写回）。
    #   失败位置进 s4 的 bit 20..25。
    # ---------------------------------------------------------------------
    mv      x6, s0
    li      x10, 0x1000
    li      x11, 0x234
    TH_ADDSL 10, 10, 11, 0          # rd=rs1: 0x1000 + (0x234 << 0)
    CHK     x10, 0x1234, 20
    FOLD    s5, x10

    li      x10, 0
    li      x11, 0x1000
    li      x12, 3
    TH_ADDSL 10, 11, 12, 1          # 0x1000 + (3 << 1) = 0x1006
    CHK     x10, 0x1006, 21
    FOLD    s5, x10

    li      x10, 0
    li      x11, -8
    li      x12, -2
    TH_ADDSL 10, 11, 12, 3          # -8 + (-2 << 3) = -24
    CHK     x10, -24, 22
    FOLD    s5, x10

    li      x10, 0
    li      x11, 0x7fffffffffffffff
    li      x12, 1
    TH_ADDSL 10, 11, 12, 2          # 回绕：0x7fff..ff + 4 = 0x8000..03
    li      x15, 0x8000000000000003
    CHK     x10, 0x8000000000000003, 23
    FOLD    s5, x10

    li      x12, 0x11
    TH_ADDSL 12, 12, 12, 3          # rd=rs1=rs2: 0x11 + (0x11 << 3) = 0x99
    CHK     x12, 0x99, 24
    FOLD    s5, x12

    # coremark 的原始字（addsl t5,t1,t5,2）：t1 = 100、t5 = 7 → 100 + 28 = 128
    li      x6, 100
    li      x30, 7
    .word   0x05e31f0b              # addsl t5, t1, t5, 2
    CHK     x30, 128, 25
    FOLD    s5, x30

    sub     x15, s0, x6             # 该段期望 0 次 trap
    CHK     x15, 0, 26
    la      s3, abort

    # ---------------------------------------------------------------------
    # 5d) XTheadBb：th.srri / th.srriw（循环右移，U-ISA-15 见 isa.md §2.8）
    #   srri ：rd = ror64(rs1, imm6)，imm6∈{0,13,63} 覆盖「原值/一般/边界」
    #   srriw：rd = sext.w(ror32(rs1[31:0], imm5))，imm5∈{0,1,13}
    #   位 27..33 记录失败项。
    # ---------------------------------------------------------------------
    mv      x6, s0
    li      x11, 0x0123456789abcdef
    TH_SRRI 10, 11, 13
    CHK     x10, 0x6f78091a2b3c4d5e, 27
    FOLD    s5, x10

    TH_SRRI 10, 11, 0               # imm6=0 → 原值
    CHKR    x10, x11, 28
    FOLD    s5, x10

    li      x12, 0x8000000000000001
    TH_SRRI 10, 12, 63              # 循环右移 63 = 循环左移 1
    CHK     x10, 3, 29
    FOLD    s5, x10

    li      x11, 0x0000000089abcdef
    TH_SRRIW 10, 11, 13
    CHK     x10, 0x6f7c4d5e, 30
    FOLD    s5, x10

    li      x12, 0x0000000040000000
    TH_SRRIW 10, 12, 1
    CHK     x10, 0x20000000, 31
    FOLD    s5, x10

    li      x11, 0x0000000089abcdef
    TH_SRRIW 10, 11, 0              # imm5=0 → 低 32 位原值，再 sext.w（负数）
    li      x15, 0xffffffff89abcdef
    CHKR    x10, x15, 32
    FOLD    s5, x10

    sub     x15, s0, x6
    CHK     x15, 0, 33
    la      s3, abort

    # ---------------------------------------------------------------------
    # 6) 收尾：写 signature + tohost
    # ---------------------------------------------------------------------
    sd      s4, 0(tp)               # w0 = 0（全部校验通过）
    sd      s5, 8(tp)               # w1 = 校验和
    sd      s0, 16(tp)              # w2 = 7（6 条门控 + 1 条 ecall）
    andi    x15, s1, 0xff
    sd      x15, 32(tp)             # w4 = ecall from U（8）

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
    .section .data
    .balign 64
    .space 64, 0
