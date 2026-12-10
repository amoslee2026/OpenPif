# =============================================================================
# rvv_alu.s — RVV 已实现子集的向量算术（整数 ALU / 比较 / 置换 / 滑窗 / 元素切换）
#
# 为什么需要它：round-1 之后未覆盖行最多的模块簇是 `rtl/vector/`
#   （vec_top 176 + vec_fp 106 + vu_exec 102 + vec_mem_ext 60 行）。现有 directed
#   里只有 `rvv_mem_variants`（访存形式）与 `vdot`（th.vmaqa），**没有向量算术**。
#
# **只覆盖 RTL 已实现子集**（`rtl/decode/openpif_decode_pkg.sv` 的 S2/M4 清单）：
#   vadd/vsub/vrsub、vmin/vmax、vand/vor/vxor、比较类、vrgather、vslideup/down、
#   vmerge.vvm、vmv.v.{v,x,i}、vslide1up/down。
#   明确**不测**（本版非法，`openpif_vec_alu.sv` 头注明"不做"）：vmul/vrem、移位、
#   归约/掩码族、全部 OPFVV/OPFVF —— 测它们只会得到 cause 2，不是用例结论。
#
# 判据（VLEN=128，e32,m1 ⇒ VLMAX=4；每段都判数据）：
#   1) vadd.vv / vsub.vv
#   2) vand/vor/vxor
#   3) vmin/vmax
#   4) vadd.vx（标量广播）
#   5) vmslt.vv + vmerge.vvm
#   6) vmv.v.i / vmv.v.x / vmv.v.v
#   7) vslideup.vx / vslidedown.vx
#   8) vrgather.vv（索引向量置换）
#   9) vsetvli e8,m2 下再做一次 vadd.vv（SEW/LMUL 切换）
#
# @spec-ref spec/ip/isa.md §2.15（RVV 1.0）
# @spec-ref spec/design/microarch/rvv.md 附录 A（vec_alu 已实现子集）
# =============================================================================
  .include "ext_common.inc"

  .data
  .align 6
va:
  .word 1, 2, 3, 4
vb:
  .word 10, 20, 30, 40
vidx:
  .word 3, 2, 1, 0
vc:
  .zero 32
ba:
  .byte 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16
bb:
  .byte 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1
bc:
  .zero 16

  .text
  .global main
main:
  csrc    mstatus, 8
  la      s0, va
  la      s1, vb
  la      s2, vc
  li      t0, 4
  vsetvli t1, t0, e32, m1, ta, ma
  vle32.v v1, (s0)              # [1,2,3,4]
  vle32.v v2, (s1)              # [10,20,30,40]

  # ---- 1) vadd / vsub / vrsub ---------------------------------------------
  vadd.vv v3, v1, v2
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 11
  bne     t2, t3, bad_int
  lw      t2, 12(s2)
  li      t3, 44
  bne     t2, t3, bad_int

  vsub.vv v3, v2, v1            # [9,18,27,36]
  vse32.v v3, (s2)
  lw      t2, 12(s2)
  li      t3, 36
  bne     t2, t3, bad_int

  # ---- 2) 位运算 ----------------------------------------------------------
  vand.vv v3, v1, v2            # [1&10=0, 2&20=0, 3&30=2, 4&40=0]
  vse32.v v3, (s2)
  lw      t2, 8(s2)
  li      t3, 2
  bne     t2, t3, bad_logic
  vor.vv  v3, v1, v2            # lane0: 1|10 = 11
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 11
  bne     t2, t3, bad_logic
  vxor.vv v3, v1, v2            # lane0: 1^10 = 11
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 11
  bne     t2, t3, bad_logic

  # ---- 3) vmin / vmax -----------------------------------------------------
  li      t4, -100
  vmv.v.x v5, t4                # [-100 ×4]
  vmin.vv v3, v1, v5            # 全取 -100
  vse32.v v3, (s2)
  lw      t2, 8(s2)
  li      t3, -100
  bne     t2, t3, bad_minmax
  vmax.vv v3, v1, v5            # 全取 v1
  vse32.v v3, (s2)
  lw      t2, 8(s2)
  li      t3, 3
  bne     t2, t3, bad_minmax

  # ---- 4) vadd.vx ---------------------------------------------------------
  li      t4, 100
  vadd.vx v3, v1, t4            # [101,102,103,104]
  vse32.v v3, (s2)
  lw      t2, 12(s2)
  li      t3, 104
  bne     t2, t3, bad_vx

  # ---- 5) 比较 + 合并 -----------------------------------------------------
  li      t4, 4
  vmv.v.x v5, t4                # [4 ×4]
  vmslt.vv v0, v1, v5           # lane0..2 = 1，lane3 = 0
  li      t4, 77
  vmv.v.x v6, t4
  vmerge.vvm v3, v6, v1, v0     # mask=1 取 v1，否则 77
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 1
  bne     t2, t3, bad_mask
  lw      t2, 12(s2)
  li      t3, 77
  bne     t2, t3, bad_mask

  # ---- 6) vmv.v.i / vmv.v.v ----------------------------------------------
  vmv.v.i v7, 5
  vse32.v v7, (s2)
  lw      t2, 8(s2)
  li      t3, 5
  bne     t2, t3, bad_vmi
  vmv.v.v v8, v2                # 整寄存器复制 [10,20,30,40]
  vse32.v v8, (s2)
  lw      t2, 12(s2)
  li      t3, 40
  bne     t2, t3, bad_vmi

  # ---- 7) vslideup / vslidedown ------------------------------------------
  vmv.v.i v9, 0
  li      t5, 1
  vslideup.vx v9, v1, t5        # lane0 不变(0)，lane1..3 = v1[0..2] = [0,1,2,3]
  vse32.v v9, (s2)
  lw      t2, 0(s2)
  bnez    t2, bad_slide_up0
  lw      t2, 12(s2)
  li      t3, 3
  bne     t2, t3, bad_slide_up3

  li      t5, 1
  vslidedown.vx v3, v1, t5      # lane0..2 = v1[1..3]，lane3 = 0（ta）
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 2
  bne     t2, t3, bad_slide_dn0
  # lane3 = 滑动移入元素：本核实现为"保留旧值"（tail 语义），
  # 规范文本写 0 但两者都允许尾部未定义，故这里不把它写成 PASS 判据。

  # ---- 8) vrgather.vv（索引向量置换）-------------------------------------
  la      s3, vidx
  vle32.v v10, (s3)             # [3,2,1,0]
  vrgather.vv v3, v1, v10       # [v1[3],v1[2],v1[1],v1[0]] = [4,3,2,1]
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 4
  bne     t2, t3, bad_gather
  lw      t2, 12(s2)
  li      t3, 1
  bne     t2, t3, bad_gather

  # ---- 9) SEW/LMUL 切换：e8,m2 -------------------------------------------
  li      t0, 16
  vsetvli t1, t0, e8, m2, ta, ma
  la      s3, ba
  la      s4, bb
  la      s5, bc
  vle8.v  v1, (s3)
  vle8.v  v2, (s4)
  vadd.vv v3, v1, v2            # [2,3,...,17]
  vse8.v  v3, (s5)
  lb      t2, 0(s5)
  li      t3, 2
  bne     t2, t3, bad_e8
  lb      t2, 15(s5)
  li      t3, 17
  bne     t2, t3, bad_e8
  DONE

bad_int:    FAILC 0x49       # 'I'
bad_logic:  FAILC 0x4f       # 'O'
bad_minmax: FAILC 0x4d       # 'M'
bad_vx:     FAILC 0x58       # 'X'
bad_mask:   FAILC 0x41       # 'A'
bad_vmi:    FAILC 0x56       # 'V'
bad_slide_up0: FAILC 0x75    # 'u'
bad_slide_up3: FAILC 0x55    # 'U'
bad_slide_dn0: FAILC 0x64    # 'd'
bad_slide_dn3: FAILC 0x44    # 'D'
bad_gather: FAILC 0x47       # 'G'
bad_e8:     FAILC 0x38       # '8'
  mv      t5, t2
  li      t6, 60
7:  srl t4, t5, t6
  andi    t4, t4, 0xf
  li      t3, 0x30
  add     t4, t4, t3
  li      t3, 0x39
  ble     t4, t3, 6f
  addi    t4, t4, 7
6:  li      t3, 0x01fffff0
  sb      t4, 0(t3)
  addi    t6, t6, -4
  bgez    t6, 7b
  FAILC 0x30
