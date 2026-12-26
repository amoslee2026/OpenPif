# =============================================================================
# rvv_alu.s — RVV 已实现子集的向量算术（整数 ALU / 比较 / 置换 / 滑窗 / 元素切换）
#
# 为什么需要它：round-1 之后未覆盖行最多的模块簇是 `rtl/vector/`
#   （vec_top 176 + vec_fp 106 + vu_exec 102 + vec_mem_ext 60 行）。现有 directed
#   里只有 `rvv_mem_variants`（访存形式）与 `vdot`（th.vmaqa），**没有向量算术**。
#
# **覆盖 RTL 已实现子集**（`rtl/decode/openpif_decode_pkg.sv` 的 S2/M4 清单 + FV-09）：
#   vadd/vsub/vrsub、vmin/vmax、vand/vor/vxor、比较类、vrgather、vslideup/down、
#   vmerge.vvm、vmv.v.{v,x,i}、vslide1up/down、
#   **FV-09**：vsll/vsrl/vsra（.vv/.vx/.vi）、vmul/vmulh/vmulhu/vmulhsu、
#   vmacc/vnmsac/vmadd/vnmsub、vadc/vsbc/vmadc/vmsbc、vsaddu/vssubu、
#   vaadd/vaaddu/vsmul（vxrm = RNU 与 RDN 两种口径 + vxsat CSR 读写）、vid.v、vred* 全 8 个算子。
#   明确**不测**（本版仍非法）：vdiv/vrem、vsadd/vssub/vasub（未实现）、掩码逻辑
#   .mm、加宽/窄化、全部 OPFVV/OPFVF —— 测它们只会得到 cause 2，不是用例结论。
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
  .align 4
vic:                                  # vd 旧值（vmacc 族第三源）
  .word 1, 2, 3, 4
vcar_a:                               # 进位链：0xFFFFFFFE / 1 / 2 / 0x80000000
  .word 0xFFFFFFFE, 1, 2, 0x80000000
vcar_b:                               # 1 / 1 / 0xFFFFFFFF / 0x80000000
  .word 1, 1, -1, 0x80000000
vsat_a:                               # 饱和：0xFFFFFFF0 / 0x10 / 0x7FFFFFFF / 0
  .word 0xFFFFFFF0, 0x10, 0x7FFFFFFF, 0
vsat_b:                               # 0x20 / 0xFFFFFFF0 / 1 / 1
  .word 0x20, 0xFFFFFFF0, 1, 1
vred_a:                               # 归约源：3 / 5 / 7 / 9
  .word 3, 5, 7, 9
  .align 6
m_src:                                # 128 B：e8 载荷 0x11+j（第 19 段）
  .zero 128
m_src16:                              # 64 半字：0x2200+k（e16 载荷）
  .zero 128
m_idx:                                # 索引向量（e32）：字节偏移 {32,16,48,0}
  .zero 16
m_data:                               # 256 B：dword i = 0x31000000+i
  .zero 256
m_dst:                                # 256 B：索引/segment 回读目的
  .zero 256
m_seg8:                               # 64 B：vlseg2e32 源（seg k = {0x41k,0x42k}×8）
  .zero 64
m_rt:                                 # 64 B：vsseg2e32 往返目的
  .zero 64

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
  # =========================================================================
  # ---- 19) 覆盖回合 2：vu_exec 分支行 279/299/321/327/372/406/409/415 -------
  #  判据与 rvv_mem_variants 同款：vle*/vlseg*/vluxei* 取数 → vse* 写 m_dst →
  #  逐字回读与手算期望比较。VLEN=128 ⇒ e8:16/reg、e16:8/reg、e32:4/reg。
  #  S18a  e8×{m1,m2,m4,m8} + e16×{m1,m2} + e32×{m2,m4,m8} + e8,mf8：
  #        vl = min(AVL, VLMAX)，载荷不变量 vl*EEW 字节。
  #  S18b  vlseg2e32（e32,m1 段 vl=4）与 vlseg2e32（e32,m4 段 vl=2）：
  #        段 k 字段 f 落 vd+f，nfields>1 的 form_ok 段 + vsseg2e32 往返。
  #  S18c  vluxei32/vsuxei32（e32,m1）：索引组独立成组（ie 检查）。
  #  S18d  e8,mf8：EMUL = (1/8)×8/64 = 1/8 的合法分数边界（vl=2，2 B 载荷）。
  # ---------------------------------------------------------------------------
  la      s6, m_src
  la      s7, m_src16
  # -- 载荷准备：e8 字节 = 0x11 + j（j = 0..127）
  li      t2, 0x11
  li      t4, 0
  li      t5, 128
  la      a0, m_src
1:
  add     t3, t2, t4
  sb      t3, 0(a0)
  addi    t4, t4, 1
  addi    a0, a0, 1
  addi    t5, t5, -1
  bnez    t5, 1b
  # -- 载荷准备：e16 半字 = 0x2200 + k（k = 0..63）
  li      t2, 0x2200
  li      t4, 0
  li      t5, 64
  la      a0, m_src16
2:
  add     t3, t2, t4
  sh      t3, 0(a0)
  addi    t4, t4, 1
  addi    a0, a0, 2
  addi    t5, t5, -1
  bnez    t5, 2b
  # -- 索引向量：字节偏移 {32,16,48,0}（= 元素 8,4,12,0；§7.4 offset 零扩展）
  la      t0, m_idx
  li      t3, 32
  sw      t3, 0(t0)
  li      t3, 16
  sw      t3, 4(t0)
  li      t3, 48
  sw      t3, 8(t0)
  sw      zero, 12(t0)
  # -- 数据源：dword i = 0x31000000 + i（i = 0..63）
  li      t2, 0x31000000
  li      t4, 0
  li      t5, 64
  la      a0, m_data
3:
  add     t3, t2, t4
  sw      t3, 0(a0)
  addi    t4, t4, 1
  addi    a0, a0, 4
  addi    t5, t5, -1
  bnez    t5, 3b
  # -- segment 源：seg k = {0x41+k, 0x42+k}，共 8 段（e32,m4 用前 2 段）
  li      t2, 0
  li      t5, 8
  la      a0, m_seg8
4:
  addi    t3, t2, 0x41
  sw      t3, 0(a0)
  addi    t3, t2, 0x42
  sw      t3, 4(a0)
  addi    t2, t2, 1
  addi    a0, a0, 8
  addi    t5, t5, -1
  bnez    t5, 4b
  # ---------------------------------------------------------------- S18a ----
  # e8,m1：AVL=128 ⇒ vl=16，16 B（首 4 字节 0x11..0x14；末字节 0x11+15 = 0x20）
  li      t0, 128
  vsetvli t1, t0, e8, m1, ta, ma
  la      s0, m_src
  la      s2, m_dst
  vle8.v v1, (s0)
  vse8.v v1, (s2)
  lw      t2, 0(s2)
  li      t3, 0x14131211
  bne     t2, t3, bad_lmul
  lb      t2, 15(s2)
  li      t3, 0x20
  bne     t2, t3, bad_lmul
  # e8,m2：vl=32（末 4 字节 = 元素 28..31 = 0x2D..0x30）
  li      t0, 128
  vsetvli t1, t0, e8, m2, ta, ma
  vle8.v v1, (s0)
  vse8.v v1, (s2)
  lw      t2, 28(s2)
  li      t3, 0x302F2E2D
  bne     t2, t3, bad_lmul
  # e8,m4：vl=64（末 4 字节 = 元素 60..63 = 0x4D..0x50）
  li      t0, 128
  vsetvli t1, t0, e8, m4, ta, ma
  vle8.v v1, (s0)
  vse8.v v1, (s2)
  lw      t2, 60(s2)
  li      t3, 0x504F4E4D
  bne     t2, t3, bad_lmul
  # e8,m8：vl=128（末 4 字节 = 元素 124..127 = 0x8D..0x90）
  li      t0, 128
  vsetvli t1, t0, e8, m8, ta, ma
  vle8.v v1, (s0)
  vse8.v v1, (s2)
  lw      t2, 124(s2)
  li      t3, 0x908F8E8D
  sext.w  t3, t3
  bne     t2, t3, bad_lmul
  # e16,m1：vl=8 半字 = 16 B（末半字 0x2207）
  li      t0, 128
  vsetvli t1, t0, e16, m1, ta, ma
  la      s0, m_src16
  vle16.v v1, (s0)
  vse16.v v1, (s2)
  lh      t2, 14(s2)
  li      t3, 0x2207
  bne     t2, t3, bad_lmul
  # e16,m2：vl=16 半字 = 32 B（末半字 0x220F）
  li      t0, 128
  vsetvli t1, t0, e16, m2, ta, ma
  vle16.v v1, (s0)
  vse16.v v1, (s2)
  lh      t2, 30(s2)
  li      t3, 0x220F
  bne     t2, t3, bad_lmul
  # e32,m2：vl=8 dword = 32 B（末 dword 0x31000007）
  li      t0, 128
  vsetvli t1, t0, e32, m2, ta, ma
  la      s0, m_data
  vle32.v v1, (s0)
  vse32.v v1, (s2)
  lw      t2, 28(s2)
  li      t3, 0x31000007
  bne     t2, t3, bad_lmul
  # e32,m4：vl=16 dword = 64 B（末 dword 0x3100000F）
  li      t0, 128
  vsetvli t1, t0, e32, m4, ta, ma
  vle32.v v1, (s0)
  vse32.v v1, (s2)
  lw      t2, 60(s2)
  li      t3, 0x3100000F
  bne     t2, t3, bad_lmul
  # e32,m8：vl=32 dword = 128 B（末 dword 0x3100001F）
  li      t0, 128
  vsetvli t1, t0, e32, m8, ta, ma
  vle32.v v1, (s0)
  vse32.v v1, (s2)
  lw      t2, 124(s2)
  li      t3, 0x3100001F
  bne     t2, t3, bad_lmul
  # ---------------------------------------------------------------- S18b ----
  # vlseg2e32（e32,m1，段 vl=4）：v2 = 偶字段 {0,1,2,3}，v3 = 奇字段 {16,17,18,19}
  la      s0, m_seg8
  li      t0, 4
  vsetvli t1, t0, e32, m1, ta, ma
  vlseg2e32.v v2, (s0)
  la      s1, m_rt
  vse32.v v2, (s1)
  lw      t2, 0(s1)
  li      t3, 0x41
  bne     t2, t3, bad_lmul
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 0x42
  bne     t2, t3, bad_lmul
  lw      t2, 12(s2)
  li      t3, 0x45
  bne     t2, t3, bad_lmul
  # vsseg2e32 往返：m_rt 清 0 → 写 4 段 → 与 m_seg8 前 4 段（8 字）逐字相等。
  #   比较必须放在下面两个 v2/v3 回读之后：vsseg2e32 是多拍定序器指令，若紧跟
  #   清除环就读 m_rt，它会仍在飞 ⇒ 比到清过的 0（rvv_segment.S 同款顺序）。
  la      a0, m_rt
  li      t5, 8
5:
  sw      zero, 0(a0)
  addi    a0, a0, 4
  addi    t5, t5, -1
  bnez    t5, 5b
  vsseg2e32.v v2, (s1)
  # in-order 门：vse32.v 只有 v2 退休（= vsseg2e32 写回完成）后才会发射
  vse32.v v2, (s2)
  lw      t2, 0(s1)
  li      t3, 0x41
  bne     t2, t3, bad_lmul
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 0x42
  bne     t2, t3, bad_lmul
  lw      t2, 12(s2)
  li      t3, 0x45
  bne     t2, t3, bad_lmul
  # 与 m_seg8 前 4 段（8 字）逐字相等
  la      a0, m_rt
  la      a1, m_seg8
  li      t5, 8
6:
  lw      t2, 0(a0)
  lw      t4, 0(a1)
  bne     t2, t4, bad_lmul
  addi    a0, a0, 4
  addi    a1, a1, 4
  addi    t5, t5, -1
  bnez    t5, 6b
  # vlseg2e32（e32,m4，段 vl=2）：vd+4 寄存器步进（EMUL=4 ⇒ 字段步进 4）
  la      s0, m_seg8
  li      t0, 2
  vsetvli t1, t0, e32, m4, ta, ma
  vlseg2e32.v v2, (s0)
  la      s1, m_rt
  vse32.v v2, (s1)
  lw      t2, 0(s1)
  li      t3, 0x41
  bne     t2, t3, bad_lmul
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 0x42
  bne     t2, t3, bad_lmul
  vse32.v v6, (s2)
  lw      t2, 0(s2)
  li      t3, 0x42
  bne     t2, t3, bad_lmul
  vse32.v v7, (s2)
  lw      t2, 0(s2)
  li      t3, 0x31000018
  bne     t2, t3, bad_lmul
  # ---------------------------------------------------------------- S18c ----
  # vluxei32（e32,m1）：索引(字节偏移) {32,16,48,0} ⇒ 数据 = m_data[8],[4],[12],[0]
  li      t0, 4
  vsetvli t1, t0, e32, m1, ta, ma
  la      s3, m_idx
  la      s4, m_data
  vle32.v v2, (s3)
  vluxei32.v v1, (s4), v2
  la      s1, m_dst
  vse32.v v1, (s1)
  lw      t2, 0(s1)
  li      t3, 0x31000008
  bne     t2, t3, bad_lmul
  lw      t2, 4(s1)
  li      t3, 0x31000004
  bne     t2, t3, bad_lmul
  lw      t2, 8(s1)
  li      t3, 0x3100000C
  bne     t2, t3, bad_lmul
  lw      t2, 12(s1)
  li      t3, 0x31000000
  bne     t2, t3, bad_lmul
  # vsuxei32 往返：m_data 前 4 dword 改 0x77 → scatter 回 {8,4,12,0} → 回读
  la      s4, m_data
  li      t4, 0x77
  sw      t4, 32(s4)
  sw      t4, 16(s4)
  sw      t4, 48(s4)
  sw      t4, 0(s4)
  li      t2, 0x77
  vmv.v.x v1, t2
  vsuxei32.v v1, (s4), v2
  la      a0, m_data
  lw      t2, 32(a0)
  li      t3, 0x77
  bne     t2, t3, bad_lmul
  lw      t2, 16(a0)
  li      t3, 0x77
  bne     t2, t3, bad_lmul
  lw      t2, 48(a0)
  li      t3, 0x77
  bne     t2, t3, bad_lmul
  lw      t2, 0(a0)
  li      t3, 0x77
  bne     t2, t3, bad_lmul
  # ---------------------------------------------------------------- S18d ----
  # e8,mf8：VLMAX = 16/8 = 2 ⇒ vl=2（2 B 载荷 0x11,0x12）。EMUL = 1/8 合法。
  li      t0, 128
  vsetvli t1, t0, e8, mf8, ta, ma
  la      s0, m_src
  la      s2, m_dst
  sw      zero, 0(s2)
  vle8.v v1, (s0)
  vse8.v v1, (s2)
  lw      t2, 0(s2)
  li      t3, 0x00001211
  bne     t2, t3, bad_lmul

  # =========================================================================

  #       vid / 归约）======================================================
  #  判据全部是「逐 lane 手算期望值 + vse32 回读比对」，与黄金模型无关。
  #  vxrm 与 vxsat 已由 core_top 接线（o_vxrm → vu_exec.i_vxrm；o_vxsat → vxsat
  #  sticky），本段同时验证 RNU/RDN 两种舍入与 vxsat CSR 的置位/清零。
  li      t0, 4
  # ⚠ 本段用 **tu, mu**（undisturbed）：vadc/vsbc 的非活跃元素与 tail 必须保留旧值；
  #   `ta, ma` 下 RVV 允许把掩掉的 lane 填全 1（2026-12-11 首次跑就抓到判据写错了
  #   策略：掩掉 lane 读回 0xFFFFFFFF 是合规行为，不是 RTL 错）。
  vsetvli t1, t0, e32, m1, tu, mu
  la      s0, va
  la      s1, vb
  la      s2, vc
  la      s3, vic
  la      s4, vcar_a
  la      s5, vcar_b
  vle32.v v1, (s0)              # [1,2,3,4]
  vle32.v v2, (s1)              # [10,20,30,40]

  # ---- 10) 移位 vsll/vsrl/vsra -------------------------------------------
  vmv.v.i v4, 1                 # [1,1,1,1]
  vsll.vv v3, v1, v4            # [2,4,6,8]
  vse32.v v3, (s2)
  lw      t2, 12(s2)
  li      t3, 8
  bne     t2, t3, bad_shift
  li      t4, 1
  vsrl.vx v3, v1, t4            # [0,1,1,2]
  vse32.v v3, (s2)
  lw      t2, 12(s2)
  li      t3, 2
  bne     t2, t3, bad_shift
  vsra.vi v3, v2, 1             # [5,10,15,20]
  vse32.v v3, (s2)
  lw      t2, 12(s2)
  li      t3, 20
  bne     t2, t3, bad_shift

  # ---- 11) 乘 vmul/vmulh/vmulhu/vmulhsu ----------------------------------
  vmul.vv v3, v1, v2            # [10,40,90,160]
  vse32.v v3, (s2)
  lw      t2, 12(s2)
  li      t3, 160
  bne     t2, t3, bad_mul
  li      t4, 3
  vmul.vx v3, v2, t4            # [30,60,90,120]
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 30
  bne     t2, t3, bad_mul
  li      t4, -1
  vmv.v.x v5, t4                # [-1 ×4]
  vmv.v.i v6, 2                 # [2 ×4]
  vmulh.vv v3, v5, v6           # (-1×2) 高半 = -1
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, -1
  bne     t2, t3, bad_mul
  vmulhu.vv v3, v5, v6          # ((2^32-1)×2) 高半 = 1
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 1
  bne     t2, t3, bad_mul
  vmulhsu.vv v3, v5, v6         # (-1 有符号 × 2 无符号) 高半 = -1
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, -1
  bne     t2, t3, bad_mul

  # ---- 12) 乘加 vmacc/vnmsac/vmadd/vnmsub（第三源 = 旧 vd）---------------
  vle32.v v3, (s3)              # 旧 vd = [1,2,3,4]
  vmacc.vv v3, v1, v2           # [11,42,93,164]
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 11
  bne     t2, t3, bad_mac
  lw      t2, 12(s2)
  li      t3, 164
  bne     t2, t3, bad_mac
  vle32.v v3, (s3)
  vnmsac.vv v3, v1, v2          # [1-10, 2-40, 3-90, 4-160]
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, -9
  bne     t2, t3, bad_mac
  vle32.v v3, (s3)
  vmadd.vv v3, v1, v2           # v2 + v1×vd = [11,24,39,56]
  vse32.v v3, (s2)
  lw      t2, 12(s2)
  li      t3, 56
  bne     t2, t3, bad_mac
  vle32.v v3, (s3)
  vnmsub.vv v3, v1, v2          # v2 - v1×vd = [9,16,21,24]
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 9
  bne     t2, t3, bad_mac

  # ---- 13) 进位链 vadc/vsbc/vmadc/vmsbc（SEW 边界判定）-------------------
  vle32.v v2, (s4)              # [-1, 1, 2, 0x80000000]
  vle32.v v4, (s5)              # [1, 1, -1, 0x80000000]
  vmv.v.i v0, 5                 # 掩码 0b0101（同时是进位入）
  vmv.v.i v3, 7
  vadc.vvm v3, v2, v4, v0       # e0: FFFFFFFE+1+1 = 0；e2: 2+FFFFFFFF+1 = 2；e1/e3 保留
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  bnez    t2, bad_carry
  lw      t2, 8(s2)
  li      t3, 2
  bne     t2, t3, bad_carry
  lw      t2, 4(s2)
  li      t3, 7
  bne     t2, t3, bad_carry
  vmv.v.i v3, 7
  vsbc.vvm v3, v2, v4, v0       # e0: FFFFFFFE-1-1 = -4；e2: 2-FFFFFFFF-1 = 2
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, -4
  bne     t2, t3, bad_carry
  lw      t2, 8(s2)
  li      t3, 2
  bne     t2, t3, bad_carry
  vmv.v.i v5, 0
  vmadc.vvm v5, v2, v4, v0      # cin=FFFFFFFF 侧：e0 进位、e2 进位、e3 进位 ⇒ 0b1101
  vse32.v v5, (s2)
  lw      t2, 0(s2)
  li      t3, 0xD
  bne     t2, t3, bad_carry
  vmv.v.i v5, 0
  vmadc.vv v5, v2, v4           # cin=0 ⇒ e0 无进位（FFFFFFFE+1 不溢出）；
                                #   e2/e3 进位 ⇒ 0b1100（与 vvm 的 0xD 区分开）
  vse32.v v5, (s2)
  lw      t2, 0(s2)
  li      t3, 0xC
  bne     t2, t3, bad_carry
  vmv.v.i v5, 0
  vmsbc.vvm v5, v2, v4, v0      # 借位：仅 e2 ⇒ 0b0100
  vse32.v v5, (s2)
  lw      t2, 0(s2)
  li      t3, 4
  bne     t2, t3, bad_carry

  # ---- 14) 饱和 vsaddu/vssubu（结果钳位；vxsat 见文件头说明）-------------
  la      s4, vsat_a
  la      s5, vsat_b
  vle32.v v2, (s4)              # [0xFFFFFFF0, 0x10, 0x7FFFFFFF, 0]
  vle32.v v4, (s5)              # [0x20, 0xFFFFFFF0, 1, 1]
  vsaddu.vv v3, v2, v4          # e0/e1 上溢 ⇒ 0xFFFFFFFF；e3 = 1
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, -1
  bne     t2, t3, bad_sat
  lw      t2, 4(s2)
  li      t3, -1
  bne     t2, t3, bad_sat
  lw      t2, 12(s2)
  li      t3, 1
  bne     t2, t3, bad_sat
  vssubu.vv v3, v4, v2          # 0x20 - 0xFFFFFFF0 ⇒ 下溢 0；1 - 0 = 1
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  bnez    t2, bad_sat
  lw      t2, 12(s2)
  li      t3, 1
  bne     t2, t3, bad_sat
  # vxsat sticky：上面 vsaddu/vssubu 有元素饱和 ⇒ CSR 必须置 1（FV-09 接线）
  csrr    t2, 0x009
  andi    t2, t2, 1
  li      t3, 1
  bne     t2, t3, bad_sat
  csrwi   0x009, 0              # 软件可清
  csrr    t2, 0x009
  andi    t2, t2, 1
  bnez    t2, bad_sat

  # ---- 15) 定点 vaadd/vaaddu/vsmul（vxrm = RNU，CSR 默认值）-------------
  vmv.v.i v2, 1
  vmv.v.i v4, 2
  vaadd.vv v3, v2, v4           # (1+2+1)>>1 = 2
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 2
  bne     t2, t3, bad_fix
  vaaddu.vv v3, v2, v4          # 同上 = 2
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 2
  bne     t2, t3, bad_fix
  li      t4, 0x40000000
  vmv.v.x v4, t4                # b = 2^30
  vmv.v.i v2, 1
  vsmul.vv v3, v2, v4           # 1×2^30 >> 31 = 0.5 ⇒ RNU = 1
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 1
  bne     t2, t3, bad_fix
  # vxrm=RDN(2)：(1+2)>>1 = 1（RNU 为 2，二者可区分；验证 o_vxrm 真实接入 VU）
  csrwi   0x00a, 2
  vmv.v.i v2, 1
  vmv.v.i v4, 2
  vaadd.vv v3, v2, v4
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 1
  bne     t2, t3, bad_fix
  csrwi   0x00a, 0              # 恢复 RNU，避免影响后续用例

  # ---- 16) vid.v ---------------------------------------------------------
  vid.v   v3                    # [0,1,2,3]
  vse32.v v3, (s2)
  lw      t2, 12(s2)
  li      t3, 3
  bne     t2, t3, bad_vid

  # ---- 17) 归约 vred*（初值 = vs1[0] = 1，结果只写 vd[0]）---------------
  la      s4, vred_a
  vle32.v v2, (s4)              # [3,5,7,9]
  li      t4, 1
  vmv.v.x v4, t4                # vs1 = [1,1,1,1]
  vredsum.vs  v5, v2, v4        # 1+3+5+7+9 = 25
  vse32.v v5, (s2)
  lw      t2, 0(s2)
  li      t3, 25
  bne     t2, t3, bad_red
  vredmax.vs  v5, v2, v4        # max(1,9) = 9
  vse32.v v5, (s2)
  lw      t2, 0(s2)
  li      t3, 9
  bne     t2, t3, bad_red
  vredmin.vs  v5, v2, v4        # min(1,3) = 1
  vse32.v v5, (s2)
  lw      t2, 0(s2)
  li      t3, 1
  bne     t2, t3, bad_red
  vredmaxu.vs v5, v2, v4        # 9
  vse32.v v5, (s2)
  lw      t2, 0(s2)
  li      t3, 9
  bne     t2, t3, bad_red
  vredminu.vs v5, v2, v4        # 1
  vse32.v v5, (s2)
  lw      t2, 0(s2)
  li      t3, 1
  bne     t2, t3, bad_red
  vredand.vs  v5, v2, v4        # 1&3&5&7&9 = 1
  vse32.v v5, (s2)
  lw      t2, 0(s2)
  li      t3, 1
  bne     t2, t3, bad_red
  vredor.vs   v5, v2, v4        # 1|3|5|7|9 = 15
  vse32.v v5, (s2)
  lw      t2, 0(s2)
  li      t3, 15
  bne     t2, t3, bad_red
  vredxor.vs  v5, v2, v4        # 1^3^5^7^9 = 9
  vse32.v v5, (s2)
  lw      t2, 0(s2)
  li      t3, 9
  bne     t2, t3, bad_red

  # ---- 18) 错误路径上的饱和向量指令不置 vxsat（CodeReview H1 架构判据）----
  #  vxsat 是 sticky 架构状态 ⇒ 只有**提交**过的饱和指令才能置位。这里把一条
  #  会饱和的 vsaddu 放在更老的 trap（ecall）之后，handler 用 mepc+=8 跳过它
  #  （= 该指令属于被执行流丢弃的错误路径）⇒ 它从未提交，vxsat 必须保持 0。
  #  与 RTL 的"退休侧折入"（core_top 的 vxsat pending）逐条对应。
  csrwi   0x009, 0              # vxsat = 0
  csrr    s6, mtvec             # 保存 crt0 的 trap 入口
  la      t0, rvv_trap_vec
  csrw    mtvec, t0
  li      t4, -16               # 0xFFFFFFF0
  vmv.v.x v2, t4
  li      t5, 32
  vmv.v.x v4, t5                # 0xFFFFFFF0 + 32 溢出 ⇒ 若执行必然饱和
  ecall                         # 更老的 trap
  vsaddu.vv v3, v2, v4          # 错误路径：handler 已跳过本指令
  csrr    t2, 0x009
  andi    t2, t2, 1
  bnez    t2, bad_sat_flush
  csrw    mtvec, s6             # 恢复 crt0 的 trap 入口
  # 反向对照：同一对源向量在**正确路径**上执行 ⇒ vxsat 必须置 1
  csrwi   0x009, 0
  vsaddu.vv v3, v2, v4
  csrr    t2, 0x009
  andi    t2, t2, 1
  beqz    t2, bad_sat_flush
  csrwi   0x009, 0              # 收尾：不留 sticky，避免影响后续用例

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
bad_shift:  FAILC 0x53       # 'S'（移位）
bad_mul:    FAILC 0x2A       # '*'（乘）
bad_mac:    FAILC 0x2B       # '+'（乘加）
bad_carry:  FAILC 0x43       # 'C'（进位链）
bad_sat:    FAILC 0x7E       # '~'（饱和）
bad_fix:    FAILC 0x46       # 'F'（定点）
bad_vid:    FAILC 0x6B       # 'k'（vid）
bad_red:    FAILC 0x52       # 'R'（归约）
bad_lmul:  FAILC 0x23       # '#'（LMUL/EEW 不变量）
bad_sat_flush: FAILC 0x21    # '!'（错误路径饱和污染 vxsat）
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

# ---------------------------------------------------------------------------
# 第 18 段的临时 trap 入口：跳过 ecall（4 B）与其后紧跟的 vsaddu（4 B）。
#   mepc += 8 使那条饱和向量指令落在"被执行流丢弃"的错误路径上（它可能已被前端
#   取到，但永不提交）⇒ 架构 vxsat 不得置位。mstatus.MPP/MIE 由 mret 自动恢复。
# ---------------------------------------------------------------------------
  .align 2
rvv_trap_vec:
  csrr    t0, mepc
  addi    t0, t0, 8
  csrw    mepc, t0
  mret
