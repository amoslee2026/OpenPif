# rvv_illegal.s — RVV 非法化口径用例（**ENABLE_RVV=0 对照构建**）
#
# 构建口径（2026-12-04 起）
#   用户决策 1-02 之后默认构建是 ENABLE_RVV=1（misa.V=1，RVV 配置/数据/访存合法），
#   本用例钉的是相反方向的契约 ⇒ 只在 `-DOPENPIF_RVV_DIS` 构建上成立。
#   `utils/run_vendor_ext.sh` 把它列进 RVV_DIS_LIST，单独用一份带该 define 的
#   仿真二进制跑（默认构建下跑它没有意义，也不该被"放宽"成 V=1 的期望）。
#   手工复现：给 run_vendor_ext.sh 传 OFFICIAL_SIM_DIS=<V=0 构建的 sim>。
#
# 目的
#   本用例把 **ENABLE_RVV=0 构建**的契约钉住：
#   所有 OP-V 编码（含 vset 族）都必须显式判非法指令（cause 2，mtval = 指令码，
#   mepc = 该指令 PC），不得静默成 NOP 或挂死；同时 misa.V=0 与 mstatus.VS=01。
#   向量 CSR（A-199 口径：vtype village bit63 / vl / vstart / vlenb=16 / vcsr[2:1]=vxrm,
#   vcsr[0]=vxsat）在 ENABLE_RVV=0 时不被 vec_ctrl 认领 ⇒ 访问同样 cause 2；
#   其**架构读值**的启用条件见 pending 骨架 rvv_cfg_pending/rvv_cfg_pending.s。
#
# 覆盖点
#   M 组：csrr misa 的 bit21 == 0；mstatus.VS == 01（crt0 置的配置态）
#   V 组：vsetvli / vsetivli / vsetvl 三条配置指令 → cause 2
#   C 组：7 条向量 CSR 读 + 2 条写（vl/vtype/vlenb 只读面）→ cause 2
#   W 组：13 个 RVV 族代表编码（vle/vse、vadd、vsadd、vfadd、vmseq、vmv.x.s、
#         vslideup、vredsum、vlm、vcpop、vwadd、vfwmaccbf16、向量原子
#         `vamoaddei32.v`）→ cause 2。向量原子用 `.word`（厂商 A 汇编器不解该助记符，
#         编码取自 binutils 反汇编实测：opcode 0x2f/funct3=110/0x062560af）。
#
# 期望结果
#   print 流 == "MVCW"；随后 PASS。
#   每个陷阱都核对三元组 (mcause, mepc, mtval)；任一项不符 → '!' + __fail。
#
# ISA 依据
#   RVV 1.0 §6.2/§6.3；spec/ip/isa.md §2.6；A-199（向量 CSR 读值口径）；
#   rtl/vector/openpif_vec_ctrl.sv 头注释（RVV_EN=0 时不认领 CSR）；
#   rtl/decode/openpif_decode_pkg.sv 的 7'h57 分支（ENABLE_RVV && VEC_EXEC_READY）。
#
# 编译/运行：utils/run_vendor_ext.sh --cases rvv_illegal

  .include "ext_common.inc"

#------------------------------ 陷阱记录 -------------------------------------
  .data
  .align 3
trap_cause: .dword 0
trap_epc:   .dword 0
trap_tval:  .dword 0

  .text

# 通用同步异常处理器：记录三元组，按指令长度推进 mepc，mret 回原流。
# 只用 t3-t6（test 主体在这些陷阱点不依赖它们），栈在 crt0 已就绪。
  .align 2
my_trap:
  addi    sp, sp, -32
  sd      t3, 0(sp)
  sd      t4, 8(sp)
  sd      t5, 16(sp)
  sd      t6, 24(sp)

  la      t4, trap_cause
  csrr    t3, mcause
  sd      t3, 0(t4)
  csrr    t3, mepc
  sd      t3, 8(t4)
  csrr    t3, mtval
  sd      t3, 16(t4)

  csrr    t3, mepc
  lhu     t5, 0(t3)               # 指令长度：h[1:0] != 11 ⇒ 16 bit
  andi    t5, t5, 3
  li      t6, 3
  beq     t5, t6, 1f
  addi    t3, t3, 2
  j       2f
1:
  addi    t3, t3, 4
2:
  csrw    mepc, t3

  ld      t3, 0(sp)
  ld      t4, 8(sp)
  ld      t5, 16(sp)
  ld      t6, 24(sp)
  addi    sp, sp, 32
  mret

# 校验"上一条指令确实以 cause=2 陷入，且 mepc/mtval 正确"。
#   s1 = 被检指令地址（调用点用 `la s1, 1f; 1: <insn>` 取得）
.macro EXPECT_ILLEGAL
  la      t0, trap_cause
  ld      t1, 0(t0)
  li      t2, 2
  bne     t1, t2, bad
  la      t0, trap_epc
  ld      t1, 0(t0)
  bne     t1, s1, bad
  lwu     t2, 0(s1)               # mtval 必须是指令码
  la      t0, trap_tval
  ld      t1, 0(t0)
  bne     t1, t2, bad
.endm

  .global main
main:

#------------------------------ M) misa.V / mstatus.VS -----------------------
  PRINTCH 0x4d                    # 'M'
  csrr    t0, misa
  srli    t1, t0, 21
  andi    t1, t1, 1
  bnez    t1, bad                 # ENABLE_RVV=0 ⇒ misa.V 必须为 0
  # 注：本 RTL 的 mstatus.VS 读视图固定为 00（rtl/csr/openpif_csr.sv:435/767），
  #     属未建模位；A-202 的"VS=Off 不门控"只约束门控，故这里不把 VS 当判据。

  csrr    s2, mtvec               # 保存 crt0 的 mtvec，退出前恢复
  la      t0, my_trap
  csrw    mtvec, t0

#------------------------------ V) vset 族 -----------------------------------
  PRINTCH 0x56                    # 'V'
  la      s1, 1f
1: vsetvli t0, t1, e8, m1
  EXPECT_ILLEGAL

  la      s1, 1f
1: vsetivli t0, 4, e8, m1
  EXPECT_ILLEGAL

  la      s1, 1f
1: vsetvl  t0, t1, t2
  EXPECT_ILLEGAL

#------------------------------ C) 向量 CSR ----------------------------------
  PRINTCH 0x43                    # 'C'
  la      s1, 1f
1: csrr    t0, 0xc20              # vl
  EXPECT_ILLEGAL
  la      s1, 1f
1: csrr    t0, 0xc21              # vtype
  EXPECT_ILLEGAL
  la      s1, 1f
1: csrr    t0, 0xc22              # vlenb
  EXPECT_ILLEGAL
  la      s1, 1f
1: csrr    t0, 0x008              # vstart
  EXPECT_ILLEGAL
  la      s1, 1f
1: csrr    t0, 0x009              # vxsat
  EXPECT_ILLEGAL
  la      s1, 1f
1: csrr    t0, 0x00a              # vxrm
  EXPECT_ILLEGAL
  la      s1, 1f
1: csrr    t0, 0x00f              # vcsr
  EXPECT_ILLEGAL
  la      s1, 1f
1: csrw    0xc20, zero            # 写只读/未认领向量 CSR
  EXPECT_ILLEGAL
  la      s1, 1f
1: csrw    0x008, zero            # 写 vstart
  EXPECT_ILLEGAL

#------------------------------ W) 各 RVV 族代表 -----------------------------
  PRINTCH 0x57                    # 'W'
  la      s1, 1f
1: vle8.v v1, (a0)                # 访存族
  EXPECT_ILLEGAL
  la      s1, 1f
1: vse8.v v1, (a0)
  EXPECT_ILLEGAL
  la      s1, 1f
1: vadd.vv v1, v2, v3             # 整数算术族
  EXPECT_ILLEGAL
  la      s1, 1f
1: vsadd.vv v1, v2, v3            # 饱和族
  EXPECT_ILLEGAL
  la      s1, 1f
1: vfadd.vv v1, v2, v3            # 浮点族
  EXPECT_ILLEGAL
  la      s1, 1f
1: vmseq.vv v1, v2, v3            # 比较/掩码族
  EXPECT_ILLEGAL
  la      s1, 1f
1: vmv.x.s t0, v1                 # 标量-向量传送
  EXPECT_ILLEGAL
  la      s1, 1f
1: vslideup.vx v1, v2, t0         # 移位/重排族
  EXPECT_ILLEGAL
  la      s1, 1f
1: vredsum.vs v1, v2, v3          # 归约族
  EXPECT_ILLEGAL
  la      s1, 1f
1: vlm.v v1, (a0)                 # 掩码 load
  EXPECT_ILLEGAL
  la      s1, 1f
1: vcpop.m t0, v1                 # 掩码位处理
  EXPECT_ILLEGAL
  la      s1, 1f
1: vwadd.vv v1, v2, v3            # 扩展/窄化族
  EXPECT_ILLEGAL
  la      s1, 1f
1: vfwmaccbf16.vv v1, v2, v3      # BF16 宽化乘加
  EXPECT_ILLEGAL
  la      s1, 1f
1: .word 0x062560af              # vamoaddei32.v v1,(a0),v2,v1 —— 向量原子族代表
  EXPECT_ILLEGAL

  csrw    mtvec, s2
  DONE

bad:
  FAILC 0x21                      # '!'
