/* A_indep_alu.S — 能力微基准 A：独立 ALU 吞吐
 *
 * 每次外层迭代 32 条**完全独立**的 add（8 个不同目的寄存器 × 4 组；源寄存器
 * s1/s2 从不被写）⇒ 无任何数据依赖链，唯一限制是 rename/dispatch/issue/retire 宽度。
 * 设计意图（spec/design/architecture.md §3/§4）：rename/dispatch/issue 6/6/6、
 * ALU 发射 8 端口、退休 6-wide ⇒ 期望 IPC 4–6（cyc/add ≤ 0.25）。
 */
#include "mb_common.h"

    MB_HEAD

    MB_LOOP L_alu
    .rept 4
    add     t0, s1, s2
    add     t1, s1, s2
    add     t2, s1, s2
    add     t3, s1, s2
    add     t4, s1, s2
    add     t6, s1, s2
    add     a0, s1, s2
    add     a1, s1, s2
    .endr
    MB_END L_alu

    MB_SNAP
