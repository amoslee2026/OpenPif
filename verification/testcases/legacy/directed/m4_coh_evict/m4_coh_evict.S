#=============================================================================
# m4_coh_evict.S —— M4-C2-2 litmus：行**驱逐**后的跨核可见性
#
# 被测对象（`spec/design/mas_cluster.md` §4.1/§4.5、`spec/ip/cache_mmu.md`、
# R3S1 p.91–92）:
#   共享 L2 是唯一一致性点（C2-2，`SHARED_L2=1`）。本核 L1D 是**写穿等价**
#   （每笔 store 后补一次单行 clean，A-125），因此「脏行」主要停留在 **L2**。
#   当 L2 的 dirty 行被**容量/索引冲突驱逐**时，硬件 MUST 先把它写回存储器，
#   否则下一个 miss 的读者会拿到陈旧值。
#
# 构造（保证驱逐，不依赖替换策略的随机性）:
#   本核 L1D：32 KB / 2 way / 256 set → set = PA[13:6]
#   共享 L2  ：256 KB / 16 way / 256 set → set = PA[13:6]
#   X = 0x8000_4000（set 0）。填充行 F(k) = X + k·0x4000（k=1..32）—— stride
#   0x4000 保持 PA[13:6] 不变 ⇒ 33 条行全部映射到**同一个 L2 set**，而该 set
#   只有 16 way ⇒ 先写入的 X **必定**被驱逐一次以上（与 LRU/随机无关）。
#
# 三段判据（位图，0 = 全过；失败码 0xC0DEE000|bitmap）:
#   A 段：hart0 写 X=V1，随后写 32 条同 set 填充行（把 X 的脏行挤出 L2）；
#         hart1 读 X == V1（bit0）、32 条填充行 == 0xF001..0xF020（bit1）。
#         ⇒ 判别「L2 驱逐 dirty 行时不写回」：不写回时 hart1 读到的是存储器
#           的初值 0，bit0 立即红。
#   B 段：hart0 写 X=V2 + 用新值重填同一批行（再次驱逐）；
#         hart1 读 X == V2（bit2）、填充行 == 0xF101..0xF120（bit3）。
#   C 段：hart1 先把 X 读进本核 L1D（bit4），再用 3 条同 set 行把自己的 2-way
#         表项挤掉，随后 hart0 写 X=V3；
#         hart1 读 X == V3（bit5）——驱逐后的重取必须拿到一致面新值，
#         陈旧的有效位/tag 别名会让它读回 V2。
#   D：hart0 最终读 X == V3（bit6，跨核最终可见性）。
#
# 所有握手变量在 NC 窗口（`0x8000_1100` 起，软件维护一致性），共享数据在
# `openpif_pma_sh()` 窗口内（A-154 ⇒ 真正参与硬件一致性）。
#
# 存储器映射（RAM 1 MiB @ 0x8000_0000；NC 窗口 = 0x80002000..0x8000_2FFF）:
#   0x80002000  signature（SIG[0..7]）
#   0x8000_1100  握手（NC）：GO/R1/C2/R2/C3/DONE
#   0x80001000  tohost（NC）
#   0x8000_4000  X（cacheable + shareable，64 B 行对齐）
#   0x8000_8000..0x8008_4000  32 条填充行（同 set，stride 0x4000）
#
# @spec-ref: spec/design/mas_cluster.md §4.1（每核 L1D 容量）/§4.5（C2-1 序列）
# @spec-ref: spec/design/mas_l2.md §10（inclusive 反标 / dirty 写回）
# @spec-ref: spec/ip/isa.md §2.10（写穿等价 ⇒ 脏行在 L2）
# @spec-ref: spec/design/assumptions.md A-125（每笔 store 后单行 clean）/A-154
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ SYN,      0x80001100
    .equ TOHOST,   0x80001000
    .equ XVAR,     0x80004000
    .equ FILL0,    0x80008000          # = X + 1·0x4000
    .equ NFILL,    32
    .equ STRIDE,   0x4000
    .equ MSMPR,    0x7f3

    .equ S_GO,     0x00
    .equ S_R1,     0x08
    .equ S_C2,     0x10
    .equ S_R2,     0x18
    .equ S_C3,     0x20
    .equ S_DONE,   0x28

    .equ V1, 0xE0E00001
    .equ V2, 0xE0E00002
    .equ V3, 0xE0E00003

_start:
    csrr    s0, mhartid
    li      t0, 4
    bltu    s0, t0, once
spin0:
    j       spin0
once:
    csrrsi  zero, MSMPR, 1              # SMPEN = 1（复位 0）
    bnez    s0, worker_h1

# ---------------------------------------------------------------------------
# hart0：写方
# ---------------------------------------------------------------------------
master:
    li      t0, SYN
    sd      zero, S_GO(t0)
    sd      zero, S_R1(t0)
    sd      zero, S_C2(t0)
    sd      zero, S_R2(t0)
    sd      zero, S_C3(t0)
    sd      zero, S_DONE(t0)

    # ---- A 段：X = V1 + 32 条同 set 填充行（驱逐 X 的脏行）----
    li      t1, XVAR
    li      t2, V1
    sd      t2, 0(t1)

    li      s3, FILL0                   # 填充指针
    li      s4, NFILL
    li      s5, STRIDE
    li      s6, 0xF000
fill_a:
    addi    s6, s6, 1
    sd      s6, 0(s3)
    add     s3, s3, s5
    addi    s4, s4, -1
    bnez    s4, fill_a

    fence   rw, rw
    li      t3, 1
    sd      t3, S_GO(t0)

    li      t4, SYN
wait_r1:
    ld      a0, S_R1(t4)
    beqz    a0, wait_r1

    # ---- B 段：X = V2 + 同批行重填（第二次驱逐）----
    li      t2, V2
    sd      t2, 0(t1)

    li      s3, FILL0
    li      s4, NFILL
    li      s5, STRIDE
    li      s6, 0xF100
fill_b:
    addi    s6, s6, 1
    sd      s6, 0(s3)
    add     s3, s3, s5
    addi    s4, s4, -1
    bnez    s4, fill_b

    fence   rw, rw
    li      t3, 1
    sd      t3, S_C2(t4)

wait_r2:
    ld      a0, S_R2(t4)                # 等 hart1 把 X 读进自己的 L1D 并挤掉
    beqz    a0, wait_r2

    # ---- C 段：X = V3 ----
    li      t1, XVAR
    li      t2, V3
    sd      t2, 0(t1)
    fence   rw, rw
    li      t3, 1
    sd      t3, S_C3(t4)

wait_done:
    ld      a0, S_DONE(t4)
    beqz    a0, wait_done

    # ---- D：最终读 + 位图合并 ----
    li      t1, XVAR
    ld      a2, 0(t1)
    li      t2, SIG_BASE
    sw      a2, 0x18(t2)                # SIG[6]
    lw      a3, 0x1c(t2)                # SIG[7]
    li      t0, 0
    li      t4, V3
    beq     a2, t4, m_ok
    ori     t0, t0, (1 << 6)
m_ok:
    or      t0, t0, a3
    sw      t0, 0x1c(t2)

    bnez    t0, fail
    j       pass

fail:
    li      t1, TOHOST
    li      t2, 0xC0DEE000
    or      t2, t2, t0
    sd      t2, 0(t1)
fspin:
    j       fspin

pass:
    li      t1, TOHOST
    li      t2, 1
    sd      t2, 0(t1)
pspin:
    j       pspin

# ---------------------------------------------------------------------------
# hart1：检查方
# ---------------------------------------------------------------------------
worker_h1:
    li      t0, SYN
w_go:
    ld      t1, S_GO(t0)
    beqz    t1, w_go

    li      s2, SIG_BASE
    li      s4, 0                       # 位图
    li      s8, STRIDE                  # 行距（同 set）

    # ---- A 段：X == V1，填充行 == 0xF001..0xF020 ----
    li      s3, XVAR
    ld      a0, 0(s3)
    sw      a0, 0x00(s2)
    li      t1, V1
    beq     a0, t1, w_a1
    ori     s4, s4, 1                   # bit0
w_a1:
    li      s3, FILL0
    li      s5, NFILL
    li      s6, 0xF000
    li      s7, 0                       # 失配计数
w_la:
    addi    s6, s6, 1
    ld      a0, 0(s3)
    beq     a0, s6, w_la_ok
    addi    s7, s7, 1
w_la_ok:
    add     s3, s3, s8
    addi    s5, s5, -1
    bnez    s5, w_la
    sw      s7, 0x04(s2)
    beqz    s7, w_a_done
    ori     s4, s4, (1 << 1)            # bit1
w_a_done:
    li      t1, 1
    sd      t1, S_R1(t0)

w_c2:
    ld      t1, S_C2(t0)
    beqz    t1, w_c2

    # ---- B 段：X == V2，填充行 == 0xF101..0xF120 ----
    li      s3, XVAR
    ld      a0, 0(s3)
    sw      a0, 0x08(s2)
    li      t1, V2
    beq     a0, t1, w_b1
    ori     s4, s4, (1 << 2)            # bit2
w_b1:
    li      s3, FILL0
    li      s5, NFILL
    li      s6, 0xF100
    li      s7, 0
w_lb:
    addi    s6, s6, 1
    ld      a0, 0(s3)
    beq     a0, s6, w_lb_ok
    addi    s7, s7, 1
w_lb_ok:
    add     s3, s3, s8
    addi    s5, s5, -1
    bnez    s5, w_lb
    sw      s7, 0x0c(s2)
    beqz    s7, w_b_done
    ori     s4, s4, (1 << 3)            # bit3
w_b_done:
    # ---- C 段准备：把 X 读进本核 L1D（bit4 记值），再用 3 条同 set 行挤掉 ----
    li      s3, XVAR
    ld      a0, 0(s3)
    sw      a0, 0x10(s2)                # SIG[4]
    li      t1, V2
    beq     a0, t1, w_c1
    ori     s4, s4, (1 << 4)            # bit4
w_c1:
    li      s3, FILL0                   # 3 条同 set 行 ⇒ 2-way 的 X 必被挤出
    ld      a0, 0(s3)
    li      s3, FILL0 + 2 * STRIDE
    ld      a0, 0(s3)
    li      s3, FILL0 + 3 * STRIDE
    ld      a0, 0(s3)

    fence   rw, rw
    li      t1, 1
    sd      t1, S_R2(t0)                # 放行 hart0 写 V3

w_c3:
    ld      t1, S_C3(t0)
    beqz    t1, w_c3

    # ---- C 段判据：驱逐后重取必须是一致面新值 ----
    li      s3, XVAR
    ld      a0, 0(s3)
    sw      a0, 0x14(s2)                # SIG[5]
    li      t1, V3
    beq     a0, t1, w_c_done
    ori     s4, s4, (1 << 5)            # bit5
w_c_done:
    sw      s4, 0x1c(s2)
    fence   rw, rw
    li      t1, 1
    sd      t1, S_DONE(t0)
wspin:
    j       wspin
