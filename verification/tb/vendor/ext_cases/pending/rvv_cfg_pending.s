# rvv_cfg_pending.s — RVV 执行面 + 向量 CSR 读值的**预置骨架（RVV_EXEC_PENDING）**
#
# 状态：**不进入 utils/run_vendor_ext.sh 的 CASE_ORDER**（默认不编译、不运行）。
# 原因：当前 RTL 参数 ENABLE_RVV=0 / VEC_EXEC_READY=0（rtl/common/openpif_params_pkg.sv），
#       openpif_vec_ctrl 的 RVV_EN=0 ⇒ 向量 CSR 不被认领、vset 族在译码期非法。
#       现状口径由 rvv_illegal 用例覆盖；本文件是"翻默认后直接启用"的验收脚本骨架。
#
# 启用条件（全部满足）
#   1) ENABLE_RVV=1 且 VEC_EXEC_READY=1（vset 合法、FU_VEC 有消费者）；
#   2) RVV_VEC_PORT / RVV_VEC_PART_READY=1（P8/IQ_P_VEC 已实例化）；
#   3) P2/P3 向量数据通路（VR 堆、整型 ALU、向量访存）落地；
#   4) 把本目录加进 utils/run_vendor_ext.sh 的 CASE_ORDER（期望流 "0123456"）。
#
# 覆盖点（翻默认后）
#   0  vsetvli t0,x0,e8,m1     : vl = VLMAX = 16；vtype = 0；vstart = 0
#   1  csrr vlenb/vtype/vl     : A-199 读值（vlenb=16；vtype 的 vill 在 bit63；vl 8 bit）
#   2  vsetivli t0,4,e32,m1,ta,ma : vl=4；vtype=0xD0（vma|vta|vsew=2）
#   3  vsetvl + 非法 vtype      : GPR 里 0x8000_0000_0000_0000 ⇒ vill=bit63、vl=0（不陷入）
#   4  vcsr 写 0b110           : 读回 [2:1]=vxrm、[0]=vxsat（A-199 口径，注意不是 RVV 1.0 文本的 bit3）
#   5  vle32/vadd.vv/vse32      : 4 元素 1+2=3 的数据通路自检
#   6  vmv.x.s / vmv.s.x        : 标量↔向量传送
#
# ISA 依据
#   RVV 1.0 §6.2–§6.4；spec/design/assumptions.md A-199（V CSR 读值口径）；
#   spec/ip/isa.md §2.6；spec/design/microarch/rvv.md；rtl/vector/openpif_vec_ctrl.sv。

  .include "ext_common.inc"

  .data
  .align 4
vsrc:  .word 1, 1, 1, 1
vdst:  .word 0, 0, 0, 0
vbad:  .dword 0x8000000000000000

  .text
  .global main
main:

#------------------------------ 0) vsetvli e8,m1 ----------------------------
  PRINTCH 0x30
  vsetvli t0, x0, e8, m1        # AVL=x0 ⇒ VLMAX = VLEN/8 = 16
  li      t1, 16
  bne     t0, t1, bad

#------------------------------ 1) A-199 CSR 读值 ---------------------------
  PRINTCH 0x31
  csrr    t0, 0xc22             # vlenb
  li      t1, 16
  bne     t0, t1, bad
  csrr    t0, 0xc21             # vtype：e8,m1 ⇒ 0
  bnez    t0, bad
  csrr    t0, 0xc20             # vl = 16
  li      t1, 16
  bne     t0, t1, bad

#------------------------------ 2) vsetivli e32,m1,ta,ma --------------------
  PRINTCH 0x32
  vsetivli t0, 4, e32, m1, ta, ma
  li      t1, 4
  bne     t0, t1, bad
  csrr    t0, 0xc21             # vtype = {vma=1,vta=1,vsew=2,vlmul=0} = 0xD0
  li      t1, 0xd0
  bne     t0, t1, bad

#------------------------------ 3) 非法 vtype ⇒ vill ------------------------
  PRINTCH 0x33
  la      t2, vbad
  ld      t2, 0(t2)
  vsetvl  t0, x0, t2            # rs2 = vtype 值
  la      t3, vbad
  ld      t3, 0(t3)
  csrr    t0, 0xc21
  srli    t0, t0, 63            # vill 在 bit63
  li      t1, 1
  bne     t0, t1, bad
  csrr    t0, 0xc20             # vill ⇒ vl = 0
  bnez    t0, bad

#------------------------------ 4) vcsr 镜像 --------------------------------
  PRINTCH 0x34
  li      t0, 0x6               # vxrm=11, vxsat=0
  csrw    0x00f, t0             # vcsr
  csrr    t1, 0x00f
  andi    t1, t1, 7
  bne     t1, t0, bad
  csrr    t1, 0x00a             # vxrm 镜像
  li      t2, 3
  bne     t1, t2, bad

#------------------------------ 5) vle/vadd/vse -----------------------------
  PRINTCH 0x35
  vsetivli t0, 4, e32, m1, ta, ma
  la      t0, vsrc
  vle32.v v1, (t0)
  li      t1, 2
  vadd.vv v2, v1, v1            # 1+1 = 2（4 元素）
  la      t0, vdst
  vse32.v v2, (t0)
  lw      t2, 0(t0)
  bne     t2, t1, bad
  lw      t2, 12(t0)
  bne     t2, t1, bad

#------------------------------ 6) vmv 标量↔向量 ----------------------------
  PRINTCH 0x36
  li      t0, 0x1234
  vmv.s.x v3, t0
  vmv.x.s t1, v3
  li      t2, 0x1234
  bne     t1, t2, bad

  DONE

bad:
  FAILC 0x21                      # '!'
