# =============================================================================
# l2cmo.s — XTheadCmo 整表 cache 维护：D 侧三级 + I 侧 + L2 三级（数据可验证）
#
# 覆盖的参考 TB 全量例域：`cache_op`（cache 维护操作）、`ISA_THEAD`（th.* 扩展）。
#   官方 cache_op 只判"能退休"；本用例每一步维护之后**读回数据**，把"维护到底
#   有没有把行/表弄对"变成架构可见判据（clean 不能丢脏数据、invalidate 之后
#   必须能重新回填、icache 失效后必须取到新指令）。
#
# 覆盖点（全部在 M 态，crt0 已置 mxstatus.XUANTIEISAEE=1 / MM=1）
#   th.dcache.call  (0x01) 整表 clean      → 数据保留
#   th.dcache.ciall (0x03) 整表 clean+inval → 回填后数据不变
#   th.dcache.iall  (0x02) 整表 invalidate  → 回填后数据不变（先 call 清干净）
#   th.icache.iall  (0x10) I 侧整表失效     → 自修改代码取到新指令
#   th.l2cache.call (0x15) L2 clean         → 数据保留
#   th.l2cache.ciall(0x17) L2 clean+inval   → 回填后数据不变
#   th.l2cache.iall (0x16) L2 invalidate    → 回填后数据不变
#
# 判据：每步后读回值 == 写入值；自修改代码段第二次执行返回值改变；全过 → DONE。
#
# @spec-ref spec/ip/isa.md §2.10（th.*cache.* 编码与语义）
# @spec-ref spec/ip/cmo.md §1.3（L2 子操作：0=clean / 1=flush / 2=invalidate）
# =============================================================================
  .include "ext_common.inc"

  .equ TOHOST, 0x8000f000

# XTheadCmo 整表形态：bits31:26=0、bit25=0、bits4:0=操作号
.macro THCMO op
  .word (0x0b | ((\op) << 20))
.endm

  .equ C_DCALL,   0x01
  .equ C_DIALL,   0x02
  .equ C_DCIALL,  0x03
  .equ C_IALL,    0x10
  .equ C_L2CALL,  0x15
  .equ C_L2IALL,  0x16
  .equ C_L2CIALL, 0x17

  .data
  .align 6                       # 64 B：单 cache line
cbuf:
  .zero 512                      # 8 行 × 64 B（引擎扫表要有跨 set 的脏行）

  .text
# 自修改代码的宿主函数：第一次返回 0x1111；把立即数改成 0x2222 并 iva 失效后
# 必须返回 0x2222（证明 I 侧维护真的作用到该行）。
  .align 2
smc_fn:
  li      a0, 0x1111
  ret

  .global main
main:
  la      s0, cbuf

# ---- 1) th.dcache.call：整表 clean，数据保留 --------------------------------
  li      t0, 0x1122334455667788
  sd      t0, 0(s0)
  fence
  THCMO   C_DCALL
  fence
  ld      t1, 0(s0)
  bne     t1, t0, bad_dcall

# ---- 2) th.dcache.ciall：clean + invalidate，回填后数据不变 -----------------
  li      t0, 0x99aabbccddeeff00
  sd      t0, 0(s0)
  fence
  THCMO   C_DCIALL
  fence
  ld      t1, 0(s0)
  bne     t1, t0, bad_dciall

# ---- 3) th.dcache.iall：先 call 清干净再整表失效 ----------------------------
  fence
  THCMO   C_DCALL
  fence
  THCMO   C_DIALL
  fence
  ld      t1, 0(s0)
  bne     t1, t0, bad_diall

# ---- 4) th.l2cache.call：L2 clean，数据保留 --------------------------------
  li      t0, 0x0f1e2d3c4b5a6978
  sd      t0, 0(s0)
  fence
  THCMO   C_L2CALL
  fence
  ld      t1, 0(s0)
  bne     t1, t0, bad_l2call

# ---- 5) th.l2cache.ciall：L2 clean + invalidate ----------------------------
  li      t0, 0x8877665544332211
  sd      t0, 0(s0)
  fence
  THCMO   C_L2CIALL
  fence
  ld      t1, 0(s0)
  bne     t1, t0, bad_l2ciall

# ---- 6) th.l2cache.iall：L2 invalidate（脏行已在上一步写回）-----------------
  fence
  THCMO   C_L2IALL
  fence
  ld      t1, 0(s0)
  bne     t1, t0, bad_l2iall

# ---- 7) th.icache.iall：自修改代码必须取到新指令 ---------------------------
  jal     smc_fn
  li      t2, 0x1111
  bne     a0, t2, bad_smc1
  la      t0, smc_fn
  li      t1, 0x00010000         # lui a0,0x1 的原编码 lui a0,1 → 0x00010537
  # 直接把 li a0,0x1111 的立即数改成 0x2222（保持指令长度/位置不变）：
  #   li a0,0x1111 展开为 lui+addi；这里改写 addi 的立即数低 12 位不可移植，
  #   因此改成写整条 lui a0,0x2 → a0 = 0x2000，期望值随之为 0x2000。
  li      t1, 0x00002537         # lui a0,0x2
  sw      t1, 0(t0)
  fence.i
  THCMO   C_IALL
  fence
  jal     smc_fn
  li      t2, 0x2000
  bne     a0, t2, bad_smc2

# ---- 8) 维护引擎扫表：脏多行后再整表 clean/invalidate（ICM_* / L_* 状态迁移）----
#   dcache.iall / icache.iall 的内部引擎按"逐行 clean → gap → invalidate"推进；
#   只脏一行时多数状态迁移走不到，这里先把 8 行（跨 set）弄脏再整表维护。
  la      s1, cbuf
  li      s2, 0
  li      s3, 8
1:
  slli    t0, s2, 6              # 64 B 行距
  add     t0, t0, s1
  li      t1, 0x5a5a
  add     t1, t1, s2
  sd      t1, 0(t0)
  addi    s2, s2, 1
  blt     s2, s3, 1b
  fence
  THCMO   C_DCALL                # 先写回
  fence
  THCMO   C_DIALL                # 再整表失效（引擎走 CLEAN→GAP→INVAL）
  fence
  THCMO   C_IALL                 # I 侧整表失效
  fence
  THCMO   C_DCIALL               # clean+invalidate 整表
  fence
  # 回读校验（维护不得丢数据）
  li      s2, 0
2:
  slli    t0, s2, 6
  add     t0, t0, s1
  ld      t1, 0(t0)
  li      t3, 0x5a5a
  add     t3, t3, s2
  bne     t1, t3, bad_engine
  addi    s2, s2, 1
  blt     s2, s3, 2b

# ---- 9) TLB 维护形式：sfence.vma 带 ASID / 带 vaddr -------------------------
  sfence.vma zero, zero
  sfence.vma zero, a0             # 带 ASID（a0 此时无意义，仅走编码路径）
  sfence.vma a0, zero             # 带 vaddr
  fence

  DONE

bad_dcall:  FAILC 0x61          # 'a'
bad_dciall: FAILC 0x62          # 'b'
bad_diall:  FAILC 0x63          # 'c'
bad_engine: FAILC 0x69          # 'i'
bad_l2call: FAILC 0x64          # 'd'
bad_l2ciall:FAILC 0x65          # 'e'
bad_l2iall: FAILC 0x66          # 'f'
bad_smc1:   FAILC 0x67          # 'g'
bad_smc2:   FAILC 0x68          # 'h'
