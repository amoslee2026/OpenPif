# =============================================================================
# m5_axi_full.S —— 总线主口（AXI4 主设备接口）软件可见行为定向用例
#
# 覆盖（R3S1 §11.1，PDF p127–129）:
#   A. NC/Device 线性通路（L1D 旁路 → L2 NC → busif NC → AXI 单拍）上的
#      **宽度矩阵**：8/4/2/1 B 写 + 读回，逐字节核对（WSTRB 字节 lane 正确性）。
#   B. **多笔 outstanding**：三条独立的 NC 读背靠背发出（主口 2 个读槽 +
#      busif 的 NC/refill 读槽并行），核对三笔数据不串号。
#   C. **同址写→读顺序**：写入后紧跟同址读（NC weak-ordered 同址保序）。
#   D. **NC 窗口写满一行后整行回读**：8 × 8 B 写 + 8 × `ld` 回读校验（每笔都是
#      一次独立的 AXI 单拍事务，B 响应逐笔返回）。
#
# 与单元测试的分工：
#   * WRAP4 突发、AxLOCK/exclusive、按 ID 乱序回收、`slvif_clk_en`、DCP 合法性判据
#     这些**软件不可达**的总线行为，由 `verification/tb/unit/tb_openpif_axi_full.sv` 覆盖
#     （`bash verification/tb/unit/run_axi_full_unit.sh`）；
#   * 本用例只覆盖「软件 → LSU → L2 NC → busif → AXI 主口 → 存储器」这条链上
#     可被程序观察到的部分（宽度、字节 lane、outstanding、顺序、响应）。
#
# 地址选择：NC 窗口 = `[0x80002000, 0x8000_3000)`（`openpif_params_pkg`
#   `TEST_OBS_BASE/END`；`m3_wbuf` 的 signature 也在这段，说明确为 NC）。
#   signature = 0x80002000..0x8000_1080，tohost = 0x80001000，数据区取
#   0x8000_1200 / 0x8000_1280（两者都在 NC 窗口内、互不重叠）。
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16) | err → FAIL。
#
# @spec-ref spec/design/mas_bus.md#2-openpif_axi_master主设备接口引擎
# @spec-ref spec/design/mas_bus.md#8-验证
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,  0x80002000
    .equ TOHOST,    0x80001000
    .equ NC_A,      0x80001200          # 宽度矩阵 + 同址写读
    .equ NC_B,      0x80001280          # 背靠背读 / 整行回读

    .equ ERR_WIDTH, 1
    .equ ERR_OUTST, 2
    .equ ERR_ORDER, 3
    .equ ERR_LINE,  4

    # 宽度矩阵的常量
    .equ W64,       0x1122334455667788
    .equ W32,       0x99AABBCC
    .equ W16,       0xDDEE
    .equ W8A,       0x5A
    .equ W8B,       0xA5

_start:
    li      tp, SIG_BASE

    # ---------------------------------------------------------------------
    # A. 宽度矩阵：8/4/2/1 B 写到同一个 16 B 窗口，再分级读回
    #    ld  +0x00 (8B) / lw +0x08 (4B) / lhu +0x0c (2B) / lbu +0x0e,+0x0f
    # ---------------------------------------------------------------------
    li      s0, NC_A
    li      t0, W64
    sd      t0, 0(s0)
    li      t0, W32
    sw      t0, 8(s0)
    li      t0, W16
    sh      t0, 12(s0)
    li      t0, W8A
    sb      t0, 14(s0)
    li      t0, W8B
    sb      t0, 15(s0)
    fence

    ld      a0, 0(s0)
    li      t0, W64
    bne     a0, t0, err_width

    lwu     a1, 8(s0)
    li      t0, W32
    bne     a1, t0, err_width

    lhu     a2, 12(s0)
    li      t0, W16
    bne     a2, t0, err_width

    lbu     a3, 14(s0)
    li      t0, W8A
    bne     a3, t0, err_width

    lbu     a4, 15(s0)
    li      t0, W8B
    bne     a4, t0, err_width

    # signature[0] = A 组读回值的折叠（8B 值异或 4B/2B/1B）
    xor     s1, a0, a1
    xor     s1, s1, a2
    xor     s1, s1, a3
    xor     s1, s1, a4
    sd      s1, 0(tp)

    # ---------------------------------------------------------------------
    # B. 多笔 outstanding：先写满 8 个 8 B 槽，再背靠背发三笔独立读
    # ---------------------------------------------------------------------
    li      s2, NC_B
    li      t3, 0x0101010101010101
    li      t1, 0x0102030405060708
    addi    s3, s2, 0
    addi    s4, s2, 8
    addi    s5, s2, 16
    sd      t1, 0(s3)
    add     t1, t1, t3
    sd      t1, 0(s4)
    add     t1, t1, t3
    sd      t1, 0(s5)
    fence

    # 三条读不依赖彼此 → 硬件可并行（主口 2 读槽 + NC 读槽）
    ld      a5, 0(s3)
    ld      a6, 0(s4)
    ld      a7, 0(s5)

    li      t0, 0x0102030405060708
    bne     a5, t0, err_outst
    li      t0, 0x0203040506070809
    bne     a6, t0, err_outst
    li      t0, 0x030405060708090A
    bne     a7, t0, err_outst

    # signature[1] = 三笔读的折叠
    xor     s1, a5, a6
    xor     s1, s1, a7
    sd      s1, 8(tp)

    # ---------------------------------------------------------------------
    # C. 同址写→读顺序（NC weak-ordered 同址必须保序）
    # ---------------------------------------------------------------------
    li      t0, 0xCAFEF00DDEADBEEF
    sd      t0, 32(s0)
    ld      a0, 32(s0)
    bne     a0, t0, err_order

    li      t0, 0x13579BDF2468ACE0
    sd      t0, 32(s0)
    ld      a0, 32(s0)
    bne     a0, t0, err_order

    sd      a0, 16(tp)                  # signature[2] = 最后一次同址回读

    # ---------------------------------------------------------------------
    # D. NC 窗口整行回读：8 × 8 B 写 + 8 × ld 校验（8 笔独立 AXI 事务）
    # ---------------------------------------------------------------------
    li      s2, NC_A
    li      t1, 0x00000000000000A0
    li      s6, 0                       # 轮数
    li      s7, 8
    addi    s3, s2, 0x40
1:  sd      t1, 0(s3)
    add     t1, t1, t3
    addi    s3, s3, 8
    addi    s6, s6, 1
    blt     s6, s7, 1b
    fence

    # 回读并逐笔核对
    li      s3, 0
    addi    s4, s2, 0x40
    li      t2, 0x00000000000000A0
    xor     s1, zero, zero
2:  ld      a0, 0(s4)
    bne     a0, t2, err_line
    xor     s1, s1, a0
    add     t2, t2, t3
    addi    s4, s4, 8
    addi    s3, s3, 1
    blt     s3, s7, 2b

    sd      s1, 24(tp)                  # signature[3] = 整行回读折叠

    # ---------------------------------------------------------------------
    # PASS
    # ---------------------------------------------------------------------
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
9:
    j       9b

# =============================================================================
# 错误出口
# =============================================================================
    .balign 4
err_width:
    li      a0, ERR_WIDTH
    j       fail
err_outst:
    li      a0, ERR_OUTST
    j       fail
err_order:
    li      a0, ERR_ORDER
    j       fail
err_line:
    li      a0, ERR_LINE
fail:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
8:
    j       8b
