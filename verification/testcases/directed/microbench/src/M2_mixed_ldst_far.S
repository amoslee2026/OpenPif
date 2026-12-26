/* M2_mixed_ldst_far.S — M 的对照：load 行与 store 行**相隔 128 B**（不同 set）
 *
 * M 把 8 条 load（offset 0..24）和 8 条 store（offset 32..56）放在同一 64 B 行，
 * 实测 2.0 cyc/mem op（0.5 条/拍）。M2 只把 store 移到 +128 B 的另一行：
 *   - M2 ≈ M ⇒ 限制来自 LSU/L1D 的端口结构（单 tag 口 / 写口与读口互斥），
 *     与"同 staging line 的转发/排序"无关；
 *   - M2 ≈ 0.5 cyc/mem op ⇒ M 的 0.5 条/拍是同 line 的干扰（转发 CAM / 写回读口）。
 */
#include "mb_common.h"

    MB_HEAD
    la      s0, dbufx                 /* load 基址：line A */
    la      s3, dbufx                 /* store 基址：同一阵列 +128 B = line C */

    MB_LOOP L_mix2
    ld      t0, 0(s0)
    sd      s2, 128(s3)
    ld      t2, 8(s0)
    sd      s2, 136(s3)
    ld      t3, 16(s0)
    sd      s2, 144(s3)
    ld      t4, 24(s0)
    sd      s2, 152(s3)
    ld      t0, 0(s0)
    sd      s2, 128(s3)
    ld      t2, 8(s0)
    sd      s2, 136(s3)
    ld      t3, 16(s0)
    sd      s2, 144(s3)
    ld      t4, 24(s0)
    sd      s2, 152(s3)
    MB_END L_mix2

    MB_SNAP

    .section .data, "aw", @progbits
    .align 6
dbufx:
    .dword 0x1111111111111111, 0x2222222222222222
    .dword 0x3333333333333333, 0x4444444444444444
    .dword 0x5555555555555555, 0x6666666666666666
    .dword 0x7777777777777777, 0x8888888888888888
    .dword 0x9999999999999999, 0xaaaaaaaaaaaaaaaa
    .dword 0xbbbbbbbbbbbbbbbb, 0xcccccccccccccccc
    .dword 0xdddddddddddddddd, 0xeeeeeeeeeeeeeeee
    .dword 0xffffffffffffffff, 0x1234567890abcdef
