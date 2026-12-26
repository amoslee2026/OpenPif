# ecc_inject.s — L1/L2 ECC 上报/注入/清除的寄存器面用例
#
# 目的
#   `openpif_ecc_report.sv` 的注错引擎（MEICR/MEICR2 one-shot 脉冲）、
#   MCER/MCER2 记录与 W0C 清除、MSBEPA/MSBEPA2 伴生地址、SCER2 只读镜像
#   没有退休证据。参考 TB 全量例/ACT 不写 0x7D6/0x7D7，本用例逐条钉住这些寄存器
#   的读、写、自清与掩码语义。
#
# 覆盖点
#   0) 清零后 MCER/MCER2 读 0
#   1) MEICR=0x6000_0003（RAMID=3 / FATAL / INJ_EN）→ 延迟 4 拍合成一次 L1 事件：
#      MCER.{ERR_VLD, ERR_FATAL, ECC_ERR}=1，RAMID=3；mip.MCIP(bit16)=1
#   2) 写 MCER=0（W0C）→ 状态与 MCIP 全部回落
#   3) MEICR=0x2000_0001（RAMID=1 / 非致命）→ ERR_VLD=1、ERR_FATAL=0、
#      FIX_CNT 递增、RAMID=1；MSBEPA/MSBEPA2 的写读路径
#   4) MEICR2/MCER2/SCER2 的寄存器面：MEICR2 掩码回读、MCER2 读 0、SCER2 只读镜像
#
# 期望结果
#   print 流 == "0123"；随后 PASS。
#
# ISA 依据
#   spec/ip/ecc.md §2/§3/§4/§5；spec/csr.md:311/:313；
#   rtl/csr/openpif_ecc_report.sv 的位域与 one-shot 时序（INJ_LAT=3）。
#
# 编译/运行：utils/run_vendor_ext.sh --cases ecc_inject

  .include "ext_common.inc"

  .equ CSR_MIP,     0x344
  .equ CSR_MCER2,   0x7C4
  .equ CSR_SCER2,   0x5C2
  .equ CSR_MCER,    0x7C8
  .equ CSR_MEICR,   0x7D6
  .equ CSR_MEICR2,  0x7D7
  .equ CSR_MSBEPA,  0x7FB
  .equ CSR_MSBEPA2, 0x7FC

  .equ MEICR_FATAL_D,  0x60000003      # RAMID=3 (D-DATA), FATAL, INJ_EN
  .equ MEICR_SBE_I,    0x20000001      # RAMID=1 (I-DATA), 非致命, INJ_EN

  # 注错脉冲在 MEICR 落盘后第 4 拍；用一段带分支依赖的循环兜足拍数，
  # 避免 4 宽流水把 6 个 nop 压成 2 拍、csrr 先于脉冲执行。
  .macro WAIT_INJ
    li      s7, 64
1:
    addi    s7, s7, -1
    bnez    s7, 1b
  .endm

  .text
  .global main
main:

#---------------------- 0) 复位口径 ------------------------------------------
  PRINTCH 0x30
  csrw    CSR_MEICR, zero
  csrw    CSR_MEICR2, zero
  csrw    CSR_MCER, zero
  csrw    CSR_MCER2, zero
  csrr    t0, CSR_MCER
  bnez    t0, bad
  csrr    t0, CSR_MCER2
  bnez    t0, bad

#---------------------- 1) L1 致命注入 ---------------------------------------
  PRINTCH 0x31
  li      t0, MEICR_FATAL_D
  csrw    CSR_MEICR, t0
  csrr    t1, CSR_MEICR              # 掩码回读
  bne     t1, t0, bad
  WAIT_INJ
  csrr    t0, CSR_MCER
  # ERR_VLD(31) / ERR_FATAL(30) / ECC_ERR(62：实现位，见 rtl 读组装)
  li      t1, 0x00000000c0000000     # VLD|FATAL
  and     t2, t0, t1
  bne     t2, t1, bad
  srli    t2, t0, 62
  andi    t2, t2, 1
  beqz    t2, bad
  # RAMID[23:21] = 3
  srli    t2, t0, 21
  andi    t2, t2, 7
  li      t3, 3
  bne     t2, t3, bad
  # MCIP = mip[16]
  csrr    t0, CSR_MIP
  li      t1, 0x10000
  and     t2, t0, t1
  bne     t2, t1, bad

#---------------------- 2) W0C 清除 ------------------------------------------
  PRINTCH 0x32
  csrw    CSR_MCER, zero
  csrr    t0, CSR_MCER
  bnez    t0, bad
  csrr    t0, CSR_MIP
  li      t1, 0x10000
  and     t2, t0, t1
  bnez    t2, bad

#---------------------- 3) L1 非致命 + MSBEPA 存储 ---------------------------
  PRINTCH 0x33
  li      t0, 0x0000000000abcdef
  csrw    CSR_MSBEPA, t0
  csrr    t1, CSR_MSBEPA
  bne     t1, t0, bad
  csrw    CSR_MSBEPA2, t0
  csrr    t1, CSR_MSBEPA2
  bne     t1, t0, bad

  li      t0, MEICR_SBE_I
  csrw    CSR_MEICR, t0
  WAIT_INJ
  csrr    t0, CSR_MCER
  li      t1, 0x80000000             # ERR_VLD
  and     t2, t0, t1
  bne     t2, t1, bad
  li      t1, 0x40000000             # ERR_FATAL 必须为 0
  and     t2, t0, t1
  bnez    t2, bad
  srli    t2, t0, 24                 # FIX_CNT[29:24]
  andi    t2, t2, 0x3f
  beqz    t2, bad
  srli    t2, t0, 21                 # RAMID = 1
  andi    t2, t2, 7
  li      t3, 1
  bne     t2, t3, bad
  csrw    CSR_MCER, zero

#---------------------- 4) L2 侧寄存器面 -------------------------------------
  li      t0, -1
  csrw    CSR_MEICR2, t0
  csrr    t1, CSR_MEICR2
  li      t2, 0x00000000e0000003     # MEICR_WMASK
  bne     t1, t2, bad
  csrw    CSR_MEICR2, zero
  csrr    t1, CSR_MCER2
  bnez    t1, bad
  csrr    t1, CSR_SCER2              # 只读镜像：读通
  csrw    CSR_MCER2, zero            # W0C 清除臂
  csrr    t1, CSR_MCER2
  bnez    t1, bad

  DONE

bad:
  FAILC   0x21
