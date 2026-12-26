/* M_mixed_ldst.S — 能力微基准 M：1 load + 1 store 混合吞吐（C 的口径判别）
 *
 * 每个单元 = 1 条独立 `ld` + 1 条独立 `sd`（地址恒定、数据来自常量寄存器 s2，
 * 无依赖），8 单元/迭代。用来回答"1 load/拍到底是 L1D 单 load 数据口，还是
 * 整个 MEM 每拍只能收 1 条"：
 *   - M ≈ 0.50 cyc/单元（2 mem uop/拍）⇒ ld+st 能并行，符合
 *     `spec/design/microarch/backend.md` §P6/P7「2 拍内 2 load + 2 store，
 *     稳态 2 mem uop/拍」的口径 ⇒ "2 load/拍"只是 architecture.md §4 的字面歧义；
 *   - M ≈ 1.00 cyc/单元 ⇒ 整个 MEM 通路每拍只收 1 条 ⇒ 与文档口径都不符（真差距）。
 */
#include "mb_common.h"

    MB_HEAD
    la      s0, dbufm                 /* load 基址 */
    la      s3, dbufm                 /* store 基址（同一行） */

    MB_LOOP L_mix
    ld      t0, 0(s0)
    sd      s2, 32(s3)
    ld      t2, 8(s0)
    sd      s2, 40(s3)
    ld      t3, 16(s0)
    sd      s2, 48(s3)
    ld      t4, 24(s0)
    sd      s2, 56(s3)
    ld      t0, 0(s0)
    sd      s2, 32(s3)
    ld      t2, 8(s0)
    sd      s2, 40(s3)
    ld      t3, 16(s0)
    sd      s2, 48(s3)
    ld      t4, 24(s0)
    sd      s2, 56(s3)
    MB_END L_mix

    MB_SNAP

    .section .data, "aw", @progbits
    .align 6
dbufm:
    .dword 0x0101010101010101, 0x0202020202020202
    .dword 0x0303030303030303, 0x0404040404040404
    .dword 0x0505050505050505, 0x0606060606060606
    .dword 0x0707070707070707, 0x0808080808080808
