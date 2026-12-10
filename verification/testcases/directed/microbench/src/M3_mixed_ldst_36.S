/* M3_mixed_ldst_36.S — 贴近真实代码的 ld:st ≈ 3.6:1 混合吞吐（CoreMark 实测 3.58:1）
 *
 * CoreMark i10 的退休 trace 里 load:store = 551,829 : 154,011 = 3.58:1（VERIFIED）。
 * M（1:1）测到 0.50 mem/拍、S（纯 store）0.25 条/拍、C（纯 load）1.0 条/拍，
 * 这三点的"端口时间"模型给 3.58:1 的预期 = 1/(0.78×1 + 0.22×4) = 0.60 mem/拍。
 * M3 直接测这个混合比 ⇒ 用来判断"7.0 需要的 0.494 mem/拍"还有多少余量。
 *
 * 每次迭代 = 14 load + 4 store（+ addi/bnez），全部命中同一行域，无依赖。
 */
#include "mb_common.h"

    MB_HEAD
    la      s0, dbufm3
    la      s3, dbufm3

    MB_LOOP L_mix3
    ld      t0, 0(s0)
    ld      t2, 8(s0)
    ld      t3, 16(s0)
    ld      t4, 24(s0)
    ld      t6, 32(s0)
    ld      a0, 40(s0)
    ld      a1, 48(s0)
    sd      s2, 256(s3)
    ld      t0, 8(s0)
    ld      t2, 16(s0)
    ld      t3, 24(s0)
    ld      t4, 32(s0)
    ld      t6, 40(s0)
    ld      a0, 48(s0)
    ld      a1, 0(s0)
    sd      s2, 264(s3)
    ld      t0, 16(s0)
    ld      t2, 24(s0)
    sd      s2, 272(s3)
    sd      s2, 280(s3)
    MB_END L_mix3

    MB_SNAP

    .section .data, "aw", @progbits
    .align 6
dbufm3:
    .rept 32
    .dword 0
    .endr
