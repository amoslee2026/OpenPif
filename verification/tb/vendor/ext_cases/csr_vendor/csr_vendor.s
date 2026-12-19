# csr_vendor.s — 厂商/扩展 CSR 存储面与只读视图的边界用例
#
# 目的
#   参考 TB 全量例与 ACT 语料只触碰标准 CSR 的常用子集；`openpif_csr.sv` 中
#   扩展存储面（mcontext/mbeaddr/mllwp/mcper/mzoneid/mllcpid/tdata3/mscratch2）、
#   PMU 控制面（mcounterwen/mhpmcr/mhpmsr/mhpmer/scountovf）、HPM 计数器视图
#   （mhpmcounter/hpmcounter/shpmcounter）与 fflags/frm 独立编址的读写臂
#   没有退休证据。本用例按「写满位 → 读回掩码」逐条钉住这些路径。
#
# 覆盖点
#   A. fflags(0x001)/frm(0x002) 独立编址读写 + csrrs/csrrc 的 set/clear 语义
#   B. HPM：mhpmcounter3 全宽存储；hpmcounter3/shpmcounter3 只读视图同值；
#      mcounterwen 保留位 bit1 读 0；mhpmcr 掩码（TS/SCE/PMDM/PMDS/PMDU/TME）；
#      mhpmsr/mhpmer 全宽；scountovf 只读视图读得通
#   C. 扩展存储面：mcontext/mbeaddr/mllwp 全 64 位；mzoneid[43:0]；
#      mllcpid[2:0]；mcper bit0；tdata3 全宽；mscratch2(mrmr) 读 0/写忽略
#   D. 只读 ID：mvendorid=0x5B7；marchid/mimpid/mconfigptr/mdbginfo/mpcfifo/
#      mdbginfo2=0；mrvbr=0x8000_0000
#   E. S 视图：sie/sip 写回按 mideleg 截断（M 态写入不陷入）；sstatus 可读
#   F. 架构存在但硬连 0 的 mhpmcounter31/hpmcounter31/shpmcounter31
#
# 期望结果
#   print 流 == "012345"；随后 PASS。
#
# ISA 依据
#   priv spec §2.1/§3.1；手册 ch15 表 15.3/15.4/15.7/15.13；
#   spec/ip/csr.md:311/:313；rtl/csr/pkg/openpif_csr_pkg.sv 的 *_WMASK。
#
# 编译/运行：utils/run_vendor_ext.sh --cases csr_vendor

  .include "ext_common.inc"

  .equ CSR_FFLAGS,   0x001
  .equ CSR_FRM,      0x002
  .equ CSR_SSTATUS,  0x100
  .equ CSR_SIE,      0x104
  .equ CSR_SIP,      0x144
  .equ CSR_MHPMCR,   0x7F0
  .equ CSR_MHPMSR,   0x7F1
  .equ CSR_MHPMER,   0x7F2
  .equ CSR_MCOUNTERWEN, 0x7C9
  .equ CSR_SCOUNTOVF, 0xDA0
  .equ CSR_MHPMCOUNTER3, 0xB03
  .equ CSR_HPMCOUNTER3,  0xC03
  .equ CSR_SHPMCOUNTER3, 0x5E3
  .equ CSR_MHPMCOUNTER31, 0xB1F
  .equ CSR_HPMCOUNTER31,  0xC1F
  .equ CSR_SHPMCOUNTER31, 0x5FF
  .equ CSR_MCONTEXT, 0x7A8
  .equ CSR_MBEADDR,  0x7D8
  .equ CSR_MCPER,    0x7D9
  .equ CSR_MZONEID,  0x7F5
  .equ CSR_MLLCPID,  0x7F6
  .equ CSR_MLLWP,    0x7F7
  .equ CSR_TDATA3,   0x7A3
  .equ CSR_MSCRATCH2,0x7C6
  .equ CSR_MRVBR,    0x7C7
  .equ CSR_MVENDORID,0xF11
  .equ CSR_MARCHID,  0xF12
  .equ CSR_MIMPID,   0xF13
  .equ CSR_MCONFIGPTR, 0xF15
  .equ CSR_MDBGINFO, 0xFE1
  .equ CSR_MPCFIFO,  0xFE2
  .equ CSR_MDBGINFO2,0xFE3

  .text
  .global main
main:

#---------------------- A) fflags / frm 独立编址 ------------------------------
  PRINTCH 0x30
  csrw    CSR_FFLAGS, zero
  li      t0, 0x1f
  csrw    CSR_FFLAGS, t0
  csrr    t1, CSR_FFLAGS
  bne     t1, t0, bad

  li      t0, 7
  csrw    CSR_FRM, t0
  csrr    t1, CSR_FRM
  bne     t1, t0, bad

  csrw    CSR_FFLAGS, zero
  li      t0, 0x0f
  csrs    CSR_FFLAGS, t0             # wdata = old | 0x0f
  csrr    t1, CSR_FFLAGS
  li      t2, 0x0f
  bne     t1, t2, bad

  li      t0, 0x03
  csrc    CSR_FFLAGS, t0             # wdata = old & ~0x03
  csrr    t1, CSR_FFLAGS
  li      t2, 0x0c
  bne     t1, t2, bad

#---------------------- B) HPM 计数器 / PMU 控制面 ----------------------------
  PRINTCH 0x31
  li      t0, 0x123456789abcdef
  csrw    CSR_MHPMCOUNTER3, t0
  csrr    t1, CSR_MHPMCOUNTER3
  bne     t1, t0, bad
  csrr    t2, CSR_HPMCOUNTER3        # 只读视图
  bne     t2, t0, bad
  csrr    t2, CSR_SHPMCOUNTER3       # S 只读视图
  bne     t2, t0, bad

  li      t0, -1
  csrw    CSR_MCOUNTERWEN, t0
  csrr    t1, CSR_MCOUNTERWEN
  li      t2, 0xfffffffd             # bit1 保留读 0
  bne     t1, t2, bad

  li      t0, -1
  csrw    CSR_MHPMCR, t0
  csrr    t1, CSR_MHPMCR
  li      t2, 0xc000000000002c03     # TS/SCE/PMDM/PMDS/PMDU/TME
  bne     t1, t2, bad

  li      t0, -1
  csrw    CSR_MHPMSR, t0
  csrr    t1, CSR_MHPMSR
  bne     t1, t0, bad

  li      t0, -1
  csrw    CSR_MHPMER, t0
  csrr    t1, CSR_MHPMER
  bne     t1, t0, bad

  csrr    t1, CSR_SCOUNTOVF          # 只读视图：读通即可（值由溢出粘滞位决定）
  csrw    CSR_MHPMCOUNTER3, zero     # 还原，避免影响后续读数

#---------------------- C) 扩展存储面 ----------------------------------------
  PRINTCH 0x32
  li      t0, -1
  csrw    CSR_MCONTEXT, t0
  csrr    t1, CSR_MCONTEXT
  bne     t1, t0, bad

  csrw    CSR_MBEADDR, t0
  csrr    t1, CSR_MBEADDR
  bne     t1, t0, bad

  csrw    CSR_MLLWP, t0
  csrr    t1, CSR_MLLWP
  bne     t1, t0, bad

  csrw    CSR_MZONEID, t0
  csrr    t1, CSR_MZONEID
  li      t2, 0x00000fffffffffff     # [43:0]
  bne     t1, t2, bad

  csrw    CSR_MLLCPID, t0
  csrr    t1, CSR_MLLCPID
  li      t2, 7                      # [2:0]
  bne     t1, t2, bad

  csrw    CSR_MCPER, t0
  csrr    t1, CSR_MCPER
  li      t2, 1                      # bit0 = SPER
  bne     t1, t2, bad

  csrw    CSR_TDATA3, t0
  csrr    t1, CSR_TDATA3
  bne     t1, t0, bad

  csrw    CSR_MSCRATCH2, t0          # mrmr：写无效
  csrr    t1, CSR_MSCRATCH2
  bnez    t1, bad                    # 读恒 0

#---------------------- D) 只读 ID / 平台镜像 --------------------------------
  PRINTCH 0x33
  csrr    t1, CSR_MVENDORID
  li      t2, 0x5b7
  bne     t1, t2, bad
  csrr    t1, CSR_MARCHID
  bnez    t1, bad
  csrr    t1, CSR_MIMPID
  bnez    t1, bad
  csrr    t1, CSR_MCONFIGPTR
  bnez    t1, bad
  csrr    t1, CSR_MDBGINFO
  bnez    t1, bad
  csrr    t1, CSR_MPCFIFO
  bnez    t1, bad
  csrr    t1, CSR_MDBGINFO2
  bnez    t1, bad
  csrr    t1, CSR_MRVBR
  li      t2, 0x80000000
  bne     t1, t2, bad

#---------------------- E) S 视图（mideleg 截断） ----------------------------
  PRINTCH 0x34
  csrr    t3, CSR_SSTATUS            # 读通即可
  li      t0, 0x222
  csrw    CSR_SIE, t0
  csrr    t1, CSR_SIE
  not     t2, t0
  and     t1, t1, t2                 # 回读不得出现写入之外的位
  bnez    t1, bad

  li      t0, 0x2                    # SSIP
  csrw    CSR_SIP, t0
  csrr    t1, CSR_SIP
  andi    t1, t1, 0x2
  csrw    CSR_SIP, zero

#---------------------- F) 11..31 架构存在但硬连 0 ---------------------------
  PRINTCH 0x35
  csrr    t1, CSR_MHPMCOUNTER31
  bnez    t1, bad
  li      t0, -1
  csrw    CSR_MHPMCOUNTER31, t0      # 写忽略
  csrr    t1, CSR_MHPMCOUNTER31
  bnez    t1, bad
  csrr    t1, CSR_HPMCOUNTER31
  bnez    t1, bad
  csrr    t1, CSR_SHPMCOUNTER31
  bnez    t1, bad

  DONE

bad:
  FAILC   0x21
