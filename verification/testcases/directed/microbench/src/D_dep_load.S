/* D_dep_load.S — 能力微基准 D：依赖 load 链（指针追逐，L1D 命中延迟）
 *
 * 每次外层迭代 32 条 `ld t0, 0(t0)`：地址由上一次 load 的结果给出（自指指针，
 * 永远命中同一行）⇒ cyc/ld = L1D 命中延迟 + 地址前递拍数。
 * 设计意图：L1D 命中 3 拍（L1D_FASTHIT=0 现状；FASTHIT=1 → 2 拍），
 * load-to-use 4 拍（spec §3）⇒ 期望 cyc/ld = 3（口径 A）/ 4（含地址前递）。
 * 若实测 >3.6，说明命中延迟或地址前递比规格多。
 */
#include "mb_common.h"

    MB_HEAD
    la      t0, dself               /* 自指指针：dself 的内容 = dself 的地址 */
    sd      t0, 0(t0)

    MB_LOOP L_depld
    .rept 32
    ld      t0, 0(t0)
    .endr
    MB_END L_depld

    MB_SNAP

    .section .data, "aw", @progbits
    .align 6
dself:
    .dword 0
