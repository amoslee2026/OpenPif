#=============================================================================
# m4_fmaacc.S —— 自研 th.fma.acc（A-232）核级定向用例（D 格式）
#
# 目的：
#   1) 语义：th.fma.acc.d 与 fmadd.d 在同一条 32 深累加链上**逐位一致**
#      （链：f = 1.0*1.0 + f，32 次 ⇒ 32.0 = 0x4040000000000000）；
#   2) 性能：同一形状的串行 FMA 链，th.fma.acc 的链拍数必须**显著低于**
#      fmadd 链（RTL 的累加数早唤醒把发射间隔从 13 拍降到 8 拍）。
#
# 判据（程序内自检，tohost=1 才算 PASS；bitmap 写 SIGN[4]）：
#   bit0  fmadd.d 链结果 != 32.0
#   bit1  th.fma.acc.d 链结果 != 32.0
#   bit2  d2 >= d1（没有变快）
#   bit3  d1 - d2 < 64 拍（收益过小，说明早唤醒没生效）
# 另通过 UART 打印 `FA:<d1>,<d2>,<f4>,<f5>`（各 16 位十六进制）供 run.sh 计算 Δ%。
#
# 编码（spec/ip/isa.md §2.17；D 格式 = fmt[26:25]=01）：
#   fmadd.d f4,f1,f2,f4      = 0x22208243
#   th.fma.acc.d f5,f1,f2,f5 = 0x2A2082DB
#   （rs3<<27 | fmt<<25 | rs2<<20 | rs1<<15 | rm(RNE)<<12 | rd<<7 | opc）
#
# @spec-ref spec/ip/isa.md §2.17；spec/design/assumptions.md#A-232
#=============================================================================

    .option norvc
    .section .text.init, "ax", @progbits
    .globl _start
_start:
    # mstatus.FS = 3（Dirty），允许浮点
    li      t0, 0x6000
    csrs    mstatus, t0

    # f1 = f2 = 1.0d；f4 = f5 = 0
    li      t0, 0x3FF0000000000000
    fmv.d.x f1, t0
    fmv.d.x f2, t0
    fmv.d.x f4, zero
    fmv.d.x f5, zero

    # ---- 链 A：fmadd.d f4,f1,f2,f4 × 32（rs3 依赖上一条结果）----
    rdcycle t3
    .rept 32
    .word   0x22208243
    .endr
    rdcycle t4
    sub     a0, t4, t3                  # d1

    # ---- 链 B：th.fma.acc.d f5,f1,f2,f5 × 32 ----
    rdcycle t3
    .rept 32
    .word   0x2A2082DB
    .endr
    rdcycle t4
    sub     a1, t4, t3                  # d2

    # ---- 结果正确性：两条链都必须得到 32.0d ----
    fmv.x.d t5, f4
    fmv.x.d t6, f5

    # ---- 判据位图 ----
    li      t0, 0                       # bitmap
    li      t1, 0x4040000000000000      # 32.0d
    beq     t5, t1, 1f
    ori     t0, t0, 1
1:  beq     t6, t1, 2f
    ori     t0, t0, 2
2:  sub     t2, a0, a1                  # d1 - d2
    blt     a1, a0, 3f
    ori     t0, t0, 4
3:  li      t1, 64
    bge     t2, t1, 4f
    ori     t0, t0, 8
4:
    # ---- 签名（NC 窗口 = DRAM 背衬）----
    li      t1, 0x80002000
    sw      a0, 0(t1)
    sw      a1, 4(t1)
    sw      t5, 8(t1)
    sw      t6, 12(t1)
    sw      t0, 16(t1)

    # ---- UART: FA:<d1>,<d2>,<f4>,<f5>\n ----
    li      t1, 0x80001800
    sd      a0, 0(t1)
    sd      a1, 8(t1)
    sd      t5, 16(t1)
    sd      t6, 24(t1)
    li      s0, 0x10000000
    li      a3, 70                      # 'F'
    sb      a3, 0(s0)
    li      a3, 65                      # 'A'
    sb      a3, 0(s0)
    li      a3, 58                      # ':'
    sb      a3, 0(s0)
    li      s1, 0x80001800
    li      s2, 4
fa_word:
    ld      s3, 0(s1)
    li      s4, 60
fa_nib:
    srl     a3, s3, s4
    andi    a3, a3, 0xf
    li      s5, 10
    blt     a3, s5, fa_dec
    addi    a3, a3, 87                  # 'a'-10
    j       fa_put
fa_dec:
    addi    a3, a3, 48                  # '0'
fa_put:
    sb      a3, 0(s0)
    addi    s4, s4, -4
    bgez    s4, fa_nib
    addi    s1, s1, 8
    addi    s2, s2, -1
    li      a3, 44                      # ','
    beqz    s2, fa_eol
    sb      a3, 0(s0)
    j       fa_word
fa_eol:
    li      a3, 10
    sb      a3, 0(s0)

    # ---- tohost ----
    li      t1, 0x80001000
    bnez    t0, fa_fail
    li      t2, 1
    sd      t2, 0(t1)
fa_pspin:
    j       fa_pspin
fa_fail:
    li      t2, 0xFACC0000
    or      t2, t2, t0
    sd      t2, 0(t1)
fa_fspin:
    j       fa_fspin
