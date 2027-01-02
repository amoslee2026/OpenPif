# i106_csr_dbg.s — I-106 最小探针：触发器组 / Cache 访问组 CSR 的存在性 + 寄存器面
#
# 目的：`tselect(0x7A0)/tdata1-3(0x7A1-3)/tcontrol(0x7A5)` 与
#       `mcins(0x7D2)/mcindex(0x7D3)/mcdata0-1(0x7D4-5)` 补齐后，10 秒内判绿。
#       这些地址原先不在 `f_csr_exists` ⇒ `csrw` cause=2 ⇒ 厂商 crt0/用例
#       （max_power_novec / didt_* 的 DTU_CONFIG、cache_op 的 READ_ICACHE_TAG）
#       在第一条 CSR 就 trap。
#
# 判据分两层：
#   1) 存在性：读写都不陷入（否则 cause=2 ⇒ __fail，print 流在该块之前截断）；
#   2) 寄存器面：写→读回与 as-built 口径一致（掩码/全宽/只读，见下）。
# 失败时先打小写字母再 __fail，TB 的 PRINT 段直接指出块号。
#
# 期望流（PROBES.md）："ABCDEFGH"
#   A tcontrol  全宽存储（图 19.14 字段位号 OCR 不唯一；厂商写完整地址）
#   B tselect   SELECT=[4:0]，高位读 0、写忽略（图 19.9）
#   C tdata1    全宽存储（图 19.10 TYPE[63:60]/DEMODE；DATA 含义随 TYPE）
#   D tdata2    全宽存储（图 19.11）
#   E tdata3    全宽存储（图 19.12 MSELECT/MVALUE/SSELECT/SVALUE）
#   F mcins     R=bit0 可写（图 19.42）；全宽存储
#   G mcindex   RID/WAY/INDEX 可写（图 19.43；厂商 0x3000_3FC0）
#   H mcdata0/1 手册 M-RO（图 19.44）⇒ 读 0、不陷入
#
# 编译/运行（plain profile，纯数字 CSR 地址，不需要 xthead）：
#   bash verification/tb/vendor/build_case.sh i106_csr_dbg
#   bash utils/run_vendor_tb.sh --local --cases i106_csr_dbg --max-cycles 50000

.macro PRINTCH ch
  li    t0, 0x01fffff0
  li    t1, \ch
  sw    t1, 0(t0)
.endm

  .text
  .global main
main:

#----------------------------- A) tcontrol (0x7A5) --------------------------
# 厂商 DTU_CONFIG 把 `la BKPT` 的完整地址写进 tcontrol 且不回读；
# 本核全宽存储，整字回读应一致。
  li    t1, 0x80000b50
  csrw  0x7a5, t1
  csrr  t2, 0x7a5
  li    t3, 0x80000b50
  bne   t2, t3, failA
  PRINTCH 0x41                  # 'A'

#------------------------------ B) tselect (0x7A0) --------------------------
  li    t1, -1
  csrw  0x7a0, t1
  csrr  t2, 0x7a0
  andi  t2, t2, 0x1f            # SELECT[4:0] 全 1
  li    t3, 0x1f
  bne   t2, t3, failB
  csrr  t2, 0x7a0
  li    t3, -32                 # ~0x1f：高位必须读 0
  and   t2, t2, t3
  bnez  t2, failB
  csrw  0x7a0, zero
  csrr  t2, 0x7a0
  bnez  t2, failB
  PRINTCH 0x42                  # 'B'

#------------------------------ C) tdata1 (0x7A1) ---------------------------
  li    t1, 0x210000000000005c  # TYPE=2(mcontrol) + DATA（厂商 DTU_CONFIG 同值）
  csrw  0x7a1, t1
  csrr  t2, 0x7a1
  bne   t2, t1, failC
  PRINTCH 0x43                  # 'C'

#------------------------------ D) tdata2 (0x7A2) ---------------------------
  li    t1, 0x80000b50
  csrw  0x7a2, t1
  csrr  t2, 0x7a2
  bne   t2, t1, failD
  PRINTCH 0x44                  # 'D'

#------------------------------ E) tdata3 (0x7A3) ---------------------------
  li    t1, 0x123456789abcdef0
  csrw  0x7a3, t1
  csrr  t2, 0x7a3
  bne   t2, t1, failE
  PRINTCH 0x45                  # 'E'

#------------------------------- F) mcins (0x7D2) ---------------------------
  li    t1, 1                   # R=bit0：发起 Cache 读请求
  csrw  0x7d2, t1
  csrr  t2, 0x7d2
  li    t3, 1
  bne   t2, t3, failF
  csrw  0x7d2, zero
  PRINTCH 0x46                  # 'F'

#------------------------------ G) mcindex (0x7D3) --------------------------
  li    t1, 0x30003fc0          # RID=3(Dcache data) + INDEX=0x3FC0（厂商同值）
  csrw  0x7d3, t1
  csrr  t2, 0x7d3
  bne   t2, t1, failG
  csrw  0x7d3, zero
  PRINTCH 0x47                  # 'G'

#--------------------------- H) mcdata0/1 (0x7D4/5) -------------------------
# 手册 M-RO；本核无 Cache 访问引擎 ⇒ 读 0、读不陷入。不做写测试：
# 本副本 ex_sys 的 E1 只读拦截只覆盖 csr[11:10]==2'b11，写 0x7D4 是静默丢弃。
  csrr  t2, 0x7d4
  bnez  t2, failH
  csrr  t2, 0x7d5
  bnez  t2, failH
  PRINTCH 0x48                  # 'H'

#-------------------------------- 通过 --------------------------------------
  la    x1, __exit
  jr    x1

#-------------------------------- 失败 --------------------------------------
failA:  PRINTCH 0x61            # 'a' → tcontrol
        j __fail
failB:  PRINTCH 0x62            # 'b' → tselect
        j __fail
failC:  PRINTCH 0x63            # 'c' → tdata1
        j __fail
failD:  PRINTCH 0x64            # 'd' → tdata2
        j __fail
failE:  PRINTCH 0x65            # 'e' → tdata3
        j __fail
failF:  PRINTCH 0x66            # 'f' → mcins
        j __fail
failG:  PRINTCH 0x67            # 'g' → mcindex
        j __fail
failH:  PRINTCH 0x68            # 'h' → mcdata0/1
        j __fail
