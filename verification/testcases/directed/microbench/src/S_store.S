/* S_store.S — 能力微基准 S：纯 store 吞吐（store drain 速率）
 *
 * 每次迭代 32 条独立 `sd`（地址在同一行内轮转、数据为常量寄存器）⇒ 直接量出
 * "store 提交/drain 多少拍一条"。
 * 文档口径：`memory.md` §38/§123「1 store/cycle 写 L1D」、`architecture.md` §4
 * 「1 store/cycle 提交」⇒ 期望 1.00 cyc/store。
 *   - S ≈ 1.0 ⇒ 纯 store 达标，M/M2 的 0.5 条/拍是 ld+st 混合时互相阻塞；
 *   - S ≈ 3.0 ⇒ store 通路本身就只有 1/3 条/拍（M/M2 的 32 拍 = 8×1 + 8×3 正好对上）。
 */
#include "mb_common.h"

    MB_HEAD
    la      s3, dbufs

    MB_LOOP L_st
    .rept 4
    sd      s2, 0(s3)
    sd      s2, 8(s3)
    sd      s2, 16(s3)
    sd      s2, 24(s3)
    sd      s2, 32(s3)
    sd      s2, 40(s3)
    sd      s2, 48(s3)
    sd      s2, 56(s3)
    .endr
    MB_END L_st

    MB_SNAP

    .section .data, "aw", @progbits
    .align 6
dbufs:
    .dword 0, 0, 0, 0, 0, 0, 0, 0
