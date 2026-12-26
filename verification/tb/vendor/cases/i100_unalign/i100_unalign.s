# i100_unalign.s — I-100 最小探针：非对齐访存（mxstatus.MM=0/1）
#
# 背景：`plic_int`（handler `sd gp,22(sp)` → cause=6）与 `sleep` 都卡在"非对齐访存"。
#       本探针是它们的**替代判据**，不依赖厂商 handler / 中断 / PLIC。
#
# 判定矩阵（每个 1 = 该项符合规范，0 = 不符合；期望 "111111"）：
#   [0] mxstatus.MM 位可写：csrc 后读回为 0（排除"MM 位没清掉"造成的假象）
#   [1] MM=0 时 `ld` 非对齐必须 trap，cause=4，mtval=该地址
#   [2] MM=0 时 `sd` 非对齐必须 trap，cause=6，mtval=该地址
#   [3] MM=1 时 `ld` 非对齐必须不 trap，且跨 8B 边界拆分的值正确
#   [4] MM=1 时 `sd` 非对齐必须不 trap，且后续对齐读回的值正确
#   [5] MM=1 时 **跨 4 KiB 页**的非对齐 `sd`/`ld` 必须完成（厂商 plic_int/sleep 的
#       handler 用 `sd gp,22(sp)`，sp = __kernel_stack-24 ⇒ 恰好跨 4 KiB 页；
#       这一项才是 plic_int/sleep 的直接替代判据）
#
# 输出：**总是**把六位以字符 '0'/'1' 打到厂商 printf 窗口（TB `+print=` 落文件），
#       期望 `print.log == "111111"`；随后按同一条件 `__exit`（magic 0x4_4433_3222）
#       或 `__fail`。任何非 "1111" 的串直接定位到失败项，无需人读 printf。
#
# 地址与数据：
#   sp 在 main 入口 16 对齐；`addi sp,sp,-128` 后仍 16 对齐。
#   非对齐地址 = sp+22（≡ 6 mod 8，与厂商 handler 的 `22(sp)` 同形态）。
#   buf = sp+32（16 对齐）：
#     sd 0x1122334455667788 -> buf[0..7]；sd 0x99AABBCCDDEEFF00 -> buf[8..15]
#     ld(buf+4) 期望 0xDDEE_FF00_1122_3344
#     sd 0x0123456789ABCDEF -> buf+4；对齐读 buf[0]=0x89AB_CDEF_5566_7788,
#                                        buf[8]=0x99AA_BBCC_0123_4567
#
# 自带 trap handler（mtvec）记录 cause/mepc/mtval 并 mepc+4 跳过；文件 `.option norvc`
# 保证每条指令 4 字节。`s0` = 累计 trap 次数。
#
# 编译/运行：
#   bash verification/tb/vendor/build_case.sh i100_unalign
#   bash utils/run_vendor_tb.sh --local --cases i100_unalign --max-cycles 50000

.macro PRINTCH ch
  li      t0, 0x01fffff0
  li      t1, \ch
  sw      t1, 0(t0)
.endm

# 把寄存器（0/1）作为字符 '0'/'1' 打印
.macro PRINTBIT reg
  li      t0, 0x01fffff0
  addi    t1, \reg, 0x30
  sw      t1, 0(t0)
.endm

  .option norvc
  .data
  .align 12
pagebuf:
  .space 8192                   # 4K 对齐；用 +0xFFE 构造跨 4K 的 8B 访问

  .text
  .p2align 2                    # crt0 的 .text 未必 4 B 对齐：入口与 handler 都必须是 4 B 对齐
  .global main
main:
  addi    sp, sp, -128
  la      t0, my_trap
  csrw    mtvec, t0

#==================== 阶段 A：MM=0，非对齐必须 trap ==========================
  li      t0, 0x8000              # mxstatus.MM（bit15）
  csrc    mxstatus, t0
  li      s6, 0                   # [0] MM 位清零读回 ok
  csrr    t2, mxstatus
  and     t2, t2, t0              # t0 = 0x8000（andi 只有 12 bit 立即数）
  bnez    t2, mm_done
  li      s6, 1
mm_done:
  addi    a0, sp, 22              # 非对齐地址（≡ 6 mod 8）
  li      s2, 0                   # [1] ld trap ok
  li      s3, 0                   # [2] sd trap ok

# --- A1: ld ---
  li      s0, 0
  ld      a1, 0(a0)
  bnez    s0, a1_trapped
  j       a1_done                 # 未 trap ⇒ s2 保持 0
a1_trapped:
  ld      t2, 0(sp)               # cause
  li      t1, 4
  bne     t2, t1, a1_done
  ld      t2, 16(sp)              # mtval
  bne     t2, a0, a1_done
  li      s2, 1
a1_done:

# --- A2: sd ---
  li      s0, 0
  sd      a1, 0(a0)
  bnez    s0, a2_trapped
  j       a2_done
a2_trapped:
  ld      t2, 0(sp)
  li      t1, 6
  bne     t2, t1, a2_done
  ld      t2, 16(sp)
  bne     t2, a0, a2_done
  li      s3, 1
a2_done:

#==================== 阶段 B：MM=1，必须拆分且数据正确 ========================
  li      t0, 0x8000
  csrs    mxstatus, t0            # MM=1
  li      s4, 0                   # [3] ld 值 ok
  li      s5, 0                   # [4] sd 值 ok
  addi    s1, sp, 32              # buf（16 对齐）
  li      t0, 0x1122334455667788
  sd      t0, 0(s1)
  li      t0, 0x99aabbccddeeff00
  sd      t0, 8(s1)

# --- B1: 非对齐读 ---
  li      s0, 0
  ld      t2, 4(s1)
  bnez    s0, b1_done             # 阶段 B 不应有 trap
  li      t3, 0xddeeff0011223344
  bne     t2, t3, b1_done
  li      s4, 1
b1_done:

# --- B2: 非对齐写 + 对齐读回 ---
  li      s0, 0
  li      t0, 0x0123456789abcdef
  sd      t0, 4(s1)
  bnez    s0, b2_done
  ld      t2, 0(s1)
  li      t3, 0x89abcdef55667788
  bne     t2, t3, b2_done
  ld      t2, 8(s1)
  li      t3, 0x99aabbcc01234567
  bne     t2, t3, b2_done
  li      s5, 1
b2_done:

#========== 阶段 B3：MM=1，跨 4 KiB 页的非对齐访问必须完成 ====================
  li      s7, 0                   # [5] 跨 4K 页 ok
  la      s8, pagebuf
  li      t0, 0xffe
  add     s8, s8, t0              # 访问 p..p+7 跨 4K（p ≡ 0xFFE mod 0x1000）
  li      s0, 0
  li      t0, 0x55aa55aa55aa55aa
  sd      t0, 0(s8)               # MM=1：应当拆分完成，不得 cause=6
  bnez    s0, b3_done
  ld      t2, 0(s8)
  bne     t2, t0, b3_done
  li      s7, 1
b3_done:

#==================== 输出四位判定，全部为 1 才 PASS =========================
  PRINTBIT s6
  PRINTBIT s2
  PRINTBIT s3
  PRINTBIT s4
  PRINTBIT s5
  PRINTBIT s7

  andi    t0, s6, 1
  beqz    t0, fail
  andi    t0, s2, 1
  beqz    t0, fail
  andi    t0, s3, 1
  beqz    t0, fail
  andi    t0, s4, 1
  beqz    t0, fail
  andi    t0, s5, 1
  beqz    t0, fail
  andi    t0, s7, 1
  beqz    t0, fail
  la      x1, __exit
  jr      x1

fail:
  la      x1, __fail
  jr      x1

#==============================================================================
# 自带 trap handler：记录 mcause/mepc/mtval，跳过故障指令（norvc ⇒ 4 字节）
# 记录区：0(sp)=cause 8(sp)=mepc 16(sp)=mtval；s0 = 累计 trap 次数
#==============================================================================
.p2align 2
my_trap:
  csrr    t3, mcause
  csrr    t4, mepc
  csrr    t5, mtval
  sd      t3, 0(sp)
  sd      t4, 8(sp)
  sd      t5, 16(sp)
  addi    t4, t4, 4
  csrw    mepc, t4
  addi    s0, s0, 1
  mret
