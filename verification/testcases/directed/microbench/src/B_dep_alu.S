/* B_dep_alu.S — 能力微基准 B：依赖链延迟
 *
 * 每次外层迭代 32 条**串行依赖**的 add（`add t0,t0,s2` 重复）：ALU 延迟 1 拍且
 * 有写回→发射前递 ⇒ 期望 IPC 恰好 1.0（cyc/add = 1.00）。
 * 若实测 >1.2，说明 ALU 结果前递多了一拍（writeback 当拍不可用）。
 */
#include "mb_common.h"

    MB_HEAD
    li      t0, 3

    MB_LOOP L_dep
    .rept 32
    add     t0, t0, s2
    .endr
    MB_END L_dep

    MB_SNAP
