/* C2_indep_load16.S — 能力微基准 C2：独立 load 吞吐（**同一 16 B 窗口**）
 *
 * 与 C 唯一差别：所有地址落在同一个 16 B L1D 数据窗口内（offset 0/8，不跨窗）。
 * 目的 = C 的根因判别：
 *   - C（offset 0/8/16/24，一半跨窗）实测 1.00 cyc/ld；
 *   - C2 若 ≈0.5 ⇒ 限制来自「跨 16 B 窗口不能同拍共读口」（gnt_nv1 条件），
 *     即 2 load/拍只在同 set 且都不跨窗时成立；
 *   - C2 若仍 ≈1.0 ⇒ 限制在「L1D 每拍只回一份 load 数据」（数据读口/写回口 1 份）。
 */
#include "mb_common.h"

    MB_HEAD
    la      s0, dbuf2

    MB_LOOP L_ld2
    .rept 16
    ld      t0, 0(s0)
    ld      t1, 8(s0)
    .endr
    MB_END L_ld2

    MB_SNAP

    .section .data, "aw", @progbits
    .align 6
dbuf2:
    .dword 0xa1a1a1a1a1a1a1a1, 0xb2b2b2b2b2b2b2b2
    .dword 0xc3c3c3c3c3c3c3c3, 0xd4d4d4d4d4d4d4d4
    .dword 0xe5e5e5e5e5e5e5e5, 0xf6f6f6f6f6f6f6f6
    .dword 0x1717171717171717, 0x2828282828282828
