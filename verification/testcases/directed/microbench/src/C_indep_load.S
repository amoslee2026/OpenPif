/* C_indep_load.S — 能力微基准 C：独立 load 吞吐（同一 cache line）
 *
 * 每次外层迭代 32 条**地址互不依赖**的 ld：base s0 恒定，偏移 0/8/16/24 循环，
 * 全部落在同一 64 B 行（dbuf 64 B 对齐）⇒ 稳态全命中 L1D，唯一限制是
 * LSU 的 load 端口数（设计意图：2 load/拍 ⇒ cyc/ld = 0.50，IPC ≈ 2 的访存占比）。
 * 若实测 ≈1.0 cyc/ld ⇒ 单 load/拍（结构性：第二端口没起作用）。
 */
#include "mb_common.h"

    MB_HEAD
    la      s0, dbuf

    MB_LOOP L_ld
    .rept 8
    ld      t0, 0(s0)
    ld      t1, 8(s0)
    ld      t2, 16(s0)
    ld      t3, 24(s0)
    .endr
    MB_END L_ld

    MB_SNAP

    .section .data, "aw", @progbits
    .align 6
dbuf:
    .dword 0x1111111111111111, 0x2222222222222222
    .dword 0x3333333333333333, 0x4444444444444444
    .dword 0x5555555555555555, 0x6666666666666666
    .dword 0x7777777777777777, 0x8888888888888888
