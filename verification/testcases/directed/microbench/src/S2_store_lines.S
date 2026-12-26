/* S2_store_lines.S — S 的对照：32 条 store 分散到 32 个不同 cache line（64 B 步长）
 *
 * S（32 条 store 全在同一行内、4 个 16 B 粒子里各 2 条）实测 **4.00 cyc/store**，
 * 远低于文档「1 store/cycle 写 L1D」。S2 只改地址分布：
 *   - S2 ≈ 1.0 ⇒ 4 拍来自"同一 16 B 粒子的部分写 ECC 读改写(RMW)/WAW 串行"，
 *     对跨行散布的 store 流（真实代码）不是问题；
 *   - S2 ≈ 4.0 ⇒ store 通路本身就是 1 条/4 拍（与地址无关），是全局吞吐差距。
 */
#include "mb_common.h"

    MB_HEAD
    la      s3, dbufL

    MB_LOOP L_st2
    .rept 4
    sd      s2, 0(s3)
    sd      s2, 64(s3)
    sd      s2, 128(s3)
    sd      s2, 192(s3)
    sd      s2, 256(s3)
    sd      s2, 320(s3)
    sd      s2, 384(s3)
    sd      s2, 448(s3)
    .endr
    MB_END L_st2

    MB_SNAP

    .section .data, "aw", @progbits
    .align 6
dbufL:
    .rept 32
    .dword 0
    .endr
