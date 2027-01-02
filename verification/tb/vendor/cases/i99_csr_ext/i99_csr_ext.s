# i99_csr_ext.s — I-99 最小验证集：厂商扩展 CSR 存在性 + RW 位
#
# 目的：I-99 台账（缺 mhcr 0x7C1 / mcor 0x7C2 / mccr2 0x7C3 / fxcr 0x800）补齐后，
#       10 秒内可判绿。判据分两层：
#         1) 存在性：`csrr`/`csrw` 不陷入（未实现 ⇒ cause=2 ⇒ 厂商 crt0 的
#            trap handler 跳到 __fail ⇒ TB 判 TEST FAIL）；
#         2) RW：写→读回，比较**明确 RW 且非固定**的位；不匹配时向厂商 printf
#            窗口写一个字符（'1'..'4'）再 __fail，TB 的 PRINT 段能直接看出是哪一个。
#
# 位选择依据（as-built 文档，若实现改为更窄的 WARL 掩码，只需改这里）：
#   mhcr  bit1 = DE          （manual p395–396；避开固定位 WB/WBR/SCK，
#                             且写 0x3→0x1 不会关 I-cache 取指）
#   mcor  W1S 操作位          （写 1 自清，只做存在性检查，不做值比较）
#   mccr2 bit0 = L2EN        （A-210：MCCR2_WMASK 含 L2EN；若 as-built 把 L2EN
#                             固定为 1，把 CHECK3 的期望值改成"读回恒 1"即可）
#   fxcr  bit31 = BP16       （A-145：FXCR bit31 选 bfloat16）
#
# 输出协议（TB `+print=` 落 print.log，判据见 verification/tb/vendor/cases/PROBES.md）：
#   进入每个 CSR 前打进度标记 'A'(mhcr) 'B'(mcor) 'C'(mccr2) 'D'(fxcr)；
#   **成功时 print.log 恰为 "ABCD"** 且 TEST PASS。
#   · 若该 CSR 不存在：`csrw` 立即 cause=2 → crt0 trap → __fail，print.log 是 "ABCD"
#     的一个前缀，最后一个字母即缺失的 CSR；
#   · 若存在但 RW 位不对：字母之后跟 '1'(mhcr) / '3'(mccr2) / '4'(fxcr)，然后 __fail。
# 编译：plain profile（纯数字 CSR 地址，不需要 xthead）：
#   bash verification/tb/vendor/build_case.sh i99_csr_ext
#   bash utils/run_vendor_tb.sh --local --cases i99_csr_ext --max-cycles 50000

.macro PRINTCH ch
  li    t0, 0x01fffff0
  li    t1, \ch
  sw    t1, 0(t0)
.endm

  .text
  .global main
main:

#------------------------------ 1) mhcr (0x7C1) ------------------------------
  PRINTCH 0x41                  # 'A'
  li    t0, 0x7c1
  li    t1, 0x3                 # IE|DE，保持 I-cache 开
  csrw  0x7c1, t1
  csrr  t2, 0x7c1
  andi  t2, t2, 0x2             # DE 置位
  beqz  t2, fail1
  li    t1, 0x1                 # 只开 IE
  csrw  0x7c1, t1
  csrr  t2, 0x7c1
  andi  t2, t2, 0x2             # DE 清零
  bnez  t2, fail1

#------------------------------ 2) mcor (0x7C2) ------------------------------
  PRINTCH 0x42                  # 'B'

# W1S 粘滞操作位：写 1 自清 ⇒ 只验证"能读能写不陷入"
  csrr  t2, 0x7c2
  csrw  0x7c2, zero
  csrr  t2, 0x7c2

#----------------------------- 3) mccr2 (0x7C3) ------------------------------
  PRINTCH 0x43                  # 'C'
  li    t1, 0
  csrw  0x7c3, t1
  csrr  t2, 0x7c3
  andi  t2, t2, 0x1             # L2EN 清 0
  bnez  t2, fail3
  li    t1, 1
  csrw  0x7c3, t1
  csrr  t2, 0x7c3
  andi  t2, t2, 0x1             # L2EN 置 1
  beqz  t2, fail3

#------------------------------ 4) fxcr (0x800) ------------------------------
  PRINTCH 0x44                  # 'D'
  li    t1, 1
  slli  t1, t1, 31              # bit31 = BP16
  csrw  0x800, t1
  csrr  t2, 0x800
  srli  t2, t2, 31
  andi  t2, t2, 0x1
  beqz  t2, fail4
  csrw  0x800, zero
  csrr  t2, 0x800
  srli  t2, t2, 31
  andi  t2, t2, 0x1
  bnez  t2, fail4

#-------------------------------- 通过 --------------------------------------
  la    x1, __exit
  jr    x1

#-------------------------------- 失败 --------------------------------------
fail1:  PRINTCH 0x31            # '1' → mhcr
        j __fail
fail3:  PRINTCH 0x33            # '3' → mccr2
        j __fail
fail4:  PRINTCH 0x34            # '4' → fxcr
        j __fail
