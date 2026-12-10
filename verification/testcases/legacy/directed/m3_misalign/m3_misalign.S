#=============================================================================
# m3_misalign.S —— OPENPIF 非对齐访存拆分定向用例（A-99）
#
# 口径（spec/ip/exceptions.md §2.7、spec/design/assumptions.md#A-99）：
#   mxstatus.MM=1（复位值）时，**普通 load/store** 的非对齐访问由硬件拆成多笔
#   自然对齐访问完成，不报 cause 4/6；MM=0 时仍报 cause 4/6。
#   AMO/LR/SC **不放宽**（原子性不能由拆分合成），始终要求自然对齐。
#
# 覆盖点：
#   1) MM=1（复位值）：lh @+1、lhu @+1、lw @+2、lw @+5、ld @+3、lw @+6
#      （跨 2/4/8 B 边界，含符号扩展与跨 8 B 块）
#   2) MM=1 的拆分 store：sw @+3（拆 1+2+1）、sd @+5（拆 1+2+1+4），
#      逐字节核对（含「上下界不得被越界改写」）
#   3) 跨 4 KB 页界（0x8000_2FFE，8 B）：拆 4+4，两页都翻译；两页都在 RAM 内
#      → 必须正确完成并能读回
#   4) MM=0：lh → cause 4、sw → cause 6，mtval = 起始 VA，且**存储器不被部分
#      写入**、出错时目的寄存器不被改写；随后恢复 MM=1
#   5) MM=1 下的 AMO：amoadd.w @+1 仍报 cause 6（不放宽原子访存）
#   跨页 + 缺页的组合（"异常时不得部分写入"的强版本）由单元测试
#   verification/tb/unit/tb_openpif_lsu_pma.sv 的 T12 覆盖（那里可以注入第二页翻译失败）。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp、link.ld 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS；任何非预期 trap 写 0xDEAD）
#
# signature（golden 由 ISS 生成，expected.txt）：
#   w0  数据校验错误位图（0 = 全过）
#   w1  折叠校验和
#   w2  全程 trap 总数（3：MM=0 的 lh/sw + AMO）
#   w3  mxstatus 读回（期望 0x00008000：只有 MM=1；本用例不开厂商门控）
#   w4  最近一次 mcause（6：AMO 非对齐）
#   w5  MM=0 sweep 的失败位图（0 = cause/mtval/无部分写入全部符合）
#   w6  MM=0 sweep 的 trap 计数（2）
#   w7..w15  未使用（0）
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的
# riscv64-unknown-elf-gcc）+ 本仓 ISS）：
#   cd verification/testcases/directed/m3_misalign && ./build.sh
#
# @spec-ref: spec/ip/exceptions.md#27（非对齐 vs 访问错误的判定次序）
# @spec-ref: spec/design/assumptions.md#A-99
# @spec-ref: spec/ip/memory_model.md（非对齐拆分 as-built）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ MX_MM,    0x8000          # mxstatus.MM（bit15，mxstatus_bitmap.md 双图定案）
    .equ MX_XT,    0x400000        # mxstatus.CUSTISAEE（bit22，A-31 推定）

    .macro CHK reg, imm, idx
    li    x15, \imm
    beq   \reg, x15, 9f
    li    x15, (1 << \idx)
    or    s4, s4, x15
9:
    .endm

    .macro CHKR ra, rb, idx
    beq   \ra, \rb, 9f
    li    x15, (1 << \idx)
    or    s4, s4, x15
9:
    .endm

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
    csrw    mtvec, x6
    li      s0, 0                   # trap 计数
    li      s1, 0                   # 最近一次 mcause
    li      s2, 0                   # 最近一次 mtval
    li      s4, 0                   # 校验位图
    li      s5, 0                   # 校验和
    la      s3, abort

    csrr    x15, mxstatus
    sd      x15, 24(tp)             # w3 = 0x8000（MM；CUSTISAEE 未开）
    li      x14, MX_MM
    and     x15, x15, x14
    CHK     x15, MX_MM, 0           # 位 0：MM 复位必须为 1

    la      s7, mis_area            # 64 B 对齐的数据区

    # ---------------------------------------------------------------------
    # 1) 基准数据：0x0123_4567_89AB_CDEF（对齐 sd）
    #    内存字节（小端）：EF CD AB 89 67 45 23 01 00 ...
    # ---------------------------------------------------------------------
    li      x13, 0x0123456789ABCDEF
    sd      x13, 0(s7)
    sd      x0,  8(s7)
    sd      x0,  16(s7)
    sd      x0,  24(s7)

    # ---------------------------------------------------------------------
    # 2) 非对齐 load（MM=1）
    # ---------------------------------------------------------------------
    lh      x5, 1(s7)               # 字节 CD AB → 0xABCD，bit15=1 → 符号扩展
    li      x15, 0xFFFFFFFFFFFFABCD
    CHKR    x5, x15, 1
    FOLD    s5, x5
    lhu     x5, 1(s7)               # 零扩展
    CHK     x5, 0xABCD, 2
    FOLD    s5, x5
    lw      x5, 2(s7)               # 0x4567_89AB
    CHK     x5, 0x456789AB, 3
    FOLD    s5, x5
    lw      x5, 5(s7)               # 字节 45 23 01 00 → 0x0001_2345
    CHK     x5, 0x12345, 4
    FOLD    s5, x5
    ld      x5, 3(s7)               # 0x0000_0001_2345_6789
    li      x15, 0x0000000123456789
    CHKR    x5, x15, 5
    FOLD    s5, x5
    lw      x5, 6(s7)               # 跨 8 B 块：0x0000_0123
    CHK     x5, 0x123, 6
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 3) 非对齐 store（MM=1）→ 逐字节核对（上下界必须保持原值）
    # ---------------------------------------------------------------------
    # sw @+3 写 0xDEAD_BEEF → +3..+6 = EF BE AD DE
    li      x13, 0xDEADBEEF
    sw      x13, 3(s7)
    lbu     x5, 3(s7)
    CHK     x5, 0xEF, 7
    lbu     x5, 4(s7)
    CHK     x5, 0xBE, 8
    lbu     x5, 5(s7)
    CHK     x5, 0xAD, 9
    lbu     x5, 6(s7)
    CHK     x5, 0xDE, 10
    lbu     x5, 2(s7)               # 下界未被写：原字节 0xAB
    CHK     x5, 0xAB, 11
    lbu     x5, 7(s7)               # 上界未被写：原字节 0x01
    CHK     x5, 0x01, 12

    # sd @+5 写 0x1122_3344_5566_7788 → +5..+12 = 88 77 66 55 44 33 22 11
    li      x13, 0x1122334455667788
    sd      x13, 5(s7)
    lbu     x5, 5(s7)
    CHK     x5, 0x88, 13
    lbu     x5, 6(s7)
    CHK     x5, 0x77, 14
    lbu     x5, 8(s7)
    CHK     x5, 0x55, 15
    lbu     x5, 12(s7)
    CHK     x5, 0x11, 16
    lbu     x5, 13(s7)
    CHK     x5, 0x00, 17             # 上界未被写（原值 0）
    # 对齐 ld 读回 +8..+15 = 55 44 33 22 11 00 00 00 → 0x0000_0011_2233_4455
    ld      x5, 8(s7)
    li      x15, 0x0000001122334455
    CHKR    x5, x15, 18
    FOLD    s5, x5

    # ---------------------------------------------------------------------
    # 4) 跨 4 KB 页界：0x8000_2FFE 的 8 B 访问落在两个页（RAM 覆盖两页）
    # ---------------------------------------------------------------------
    li      s8, 0x80003000          # 页对齐的目标页首
    li      x13, 0x0F1E2D3C4B5A6978
    sd      x13, -2(s8)             # 非对齐 sd：0x8000_2FFE..0x8000_3005
    ld      x5, -2(s8)              # 非对齐 ld：必须读回同一个值
    CHKR    x5, x13, 19
    FOLD    s5, x5
    lbu     x5, 0(s8)               # 页界上的字节 = 写入值的第 3 字节 0x5A
    CHK     x5, 0x5A, 20

    # ---------------------------------------------------------------------
    # 5) MM=0：同一笔非对齐 lh / sw 必须报 cause 4 / 6
    # ---------------------------------------------------------------------
    li      s9, 0                   # MM=0 sweep 的失败位图
    li      s10, 0                  # 该 sweep 的 trap 计数
    li      x14, MX_MM
    csrc    mxstatus, x14           # MM = 0

    # 5a) lh @+1 → cause 4，mtval = 起始 VA，目的寄存器不被改写
    li      x5, 0x7777
    mv      x6, s0
    la      s3, mm0_after_lh
    lh      x5, 1(s7)
mm0_after_lh:
    sub     x15, s0, x6
    li      x14, 1
    beq     x15, x14, 1f
    ori     s9, s9, 1               # bit0：没有产生恰好 1 次 trap
    j       2f
1:
    addi    s10, s10, 1
2:
    andi    x15, s1, 0xff
    li      x14, 4
    beq     x15, x14, 3f
    ori     s9, s9, 2               # bit1：mcause != 4
3:
    la      x14, mis_area+1
    beq     s2, x14, 4f
    ori     s9, s9, 4               # bit2：mtval != 起始 VA
4:
    li      x15, 0x7777
    beq     x5, x15, 5f
    ori     s9, s9, 8               # bit3：出错时目的寄存器被改写
5:

    # 5b) sw @+3 → cause 6，mtval = 起始 VA，且存储器不被部分写入
    lbu     x10, 3(s7)              # 原字节
    mv      x6, s0
    la      s3, mm0_after_sw
    li      x13, 0xAABBCCDD
    sw      x13, 3(s7)
mm0_after_sw:
    sub     x15, s0, x6
    li      x14, 1
    beq     x15, x14, 6f
    ori     s9, s9, 16              # bit4：没有产生恰好 1 次 trap
    j       7f
6:
    addi    s10, s10, 1
7:
    andi    x15, s1, 0xff
    li      x14, 6
    beq     x15, x14, 8f
    ori     s9, s9, 32              # bit5：mcause != 6
8:
    la      x14, mis_area+3
    beq     s2, x14, 9f
    ori     s9, s9, 64              # bit6：mtval != 起始 VA
9:
    lbu     x11, 3(s7)
    beq     x10, x11, 10f
    ori     s9, s9, 128             # bit7：存储器被部分写入
10:

    sd      s9, 40(tp)              # w5 = 0
    sd      s10, 48(tp)             # w6 = 2

    li      x14, MX_MM
    csrs    mxstatus, x14           # 恢复 MM = 1
    csrr    x15, mxstatus
    li      x14, MX_MM
    and     x15, x15, x14
    CHK     x15, MX_MM, 21
    la      s3, abort

    # ---------------------------------------------------------------------
    # 6) MM=1 下的 AMO：仍报 cause 6（不放宽原子访存）
    # ---------------------------------------------------------------------
    mv      x6, s0
    la      s3, amo_after
    li      x13, 1
    addi    x11, s7, 1              # 非对齐地址（rs1）
    # amoadd.w x5, x13, (x11)：本用例 -march 只有 rv64i，用 .insn 直接给编码
    # （opcode=0x2f、funct3=010（.W）、funct5=00000（ADD）、rd=x5、rs1=x11、rs2=x13）
    .insn r 0x2f, 2, 0, x5, x11, x13
amo_after:
    sub     x15, s0, x6
    li      x14, 1
    CHKR    x15, x14, 22
    andi    x15, s1, 0xff
    li      x14, 6
    CHKR    x15, x14, 23
    la      x14, mis_area+1
    beq     s2, x14, 11f
    li      x15, (1 << 24)
    or      s4, s4, x15
11:
    la      s3, abort

    # ---------------------------------------------------------------------
    # 7) 收尾
    # ---------------------------------------------------------------------
    sd      s4, 0(tp)
    sd      s5, 8(tp)
    sd      s0, 16(tp)
    andi    x15, s1, 0xff
    sd      x15, 32(tp)

    li      x14, TOHOST
    li      x15, 1
    sd      x15, 0(x14)
done:
    j       done

abort:
    li      x14, TOHOST
    li      x15, 0xDEAD
    sd      x15, 0(x14)
abort_spin:
    j       abort_spin

m_trap:
    csrr    s1, mcause
    csrr    s2, mtval
    addi    s0, s0, 1
    csrw    mepc, s3
    li      x14, 0x1800
    csrs    mstatus, x14
    mret

#=============================================================================
    .section .data
    .balign 64
mis_area:
    .space 64, 0
