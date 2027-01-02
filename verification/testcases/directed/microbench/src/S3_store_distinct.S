/* S3_store_distinct.S — S/S2 的第三次对照：**每次迭代 32 条 store 全部不同地址**
 *
 * S（同 16 B 粒子重复 4 轮）与 S2（32 行、但每行重复 4 轮）都含"同地址 WAW 重复"，
 * 无法区分"端口速率"与"store→store WAW 串行"。S3 去掉重复：32 条 store 落到
 * 32 个互不相同的 64 B 行（跨 2 KiB），WAW 距离 = 32 条 store ⇒ 不再有同址串行。
 *   - S3 ≈ 1.0 ⇒ S/S2 的 4 拍来自同址 WAW/同粒子部分写，跨行 store 流达标；
 *   - S3 ≈ 4.0 ⇒ store 通路本身 1 条/4 拍（与地址无关的全局差距）。
 */
#include "mb_common.h"

    MB_HEAD
    la      s3, dbufd

    MB_LOOP L_st3
    sd      s2, 0(s3)
    sd      s2, 64(s3)
    sd      s2, 128(s3)
    sd      s2, 192(s3)
    sd      s2, 256(s3)
    sd      s2, 320(s3)
    sd      s2, 384(s3)
    sd      s2, 448(s3)
    sd      s2, 512(s3)
    sd      s2, 576(s3)
    sd      s2, 640(s3)
    sd      s2, 704(s3)
    sd      s2, 768(s3)
    sd      s2, 832(s3)
    sd      s2, 896(s3)
    sd      s2, 960(s3)
    sd      s2, 1024(s3)
    sd      s2, 1088(s3)
    sd      s2, 1152(s3)
    sd      s2, 1216(s3)
    sd      s2, 1280(s3)
    sd      s2, 1344(s3)
    sd      s2, 1408(s3)
    sd      s2, 1472(s3)
    sd      s2, 1536(s3)
    sd      s2, 1600(s3)
    sd      s2, 1664(s3)
    sd      s2, 1728(s3)
    sd      s2, 1792(s3)
    sd      s2, 1856(s3)
    sd      s2, 1920(s3)
    sd      s2, 1984(s3)
    MB_END L_st3

    MB_SNAP

    .section .data, "aw", @progbits
    .align 6
dbufd:
    .rept 256
    .dword 0
    .endr
