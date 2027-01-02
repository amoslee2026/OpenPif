/* F_nottaken_br.S — 能力微基准 F：not-taken 分支密集（可预测）
 *
 * 每个单元 = 3 条独立 add + 1 条**永不 taken** 的 `beq zero,t1`（t1=1）⇒ 每 4 条
 * 指令一条 not-taken 分支；每次外层迭代 8 个单元（8 条分支）+ 2 条循环开销。
 * 设计意图：not-taken 分支不该产生取指气泡 ⇒ IPC ≥ 3（cyc/单元 ≤ 1.33）。
 * 若实测 ≈1 cyc/instr（IPC≈1）⇒ 前端在每条 not-taken 分支上都停拍。
 */
#include "mb_common.h"

    MB_HEAD

    MB_LOOP L_nt
    .rept 8
    add     t2, s1, s2
    add     t3, s1, s2
    add     t4, s1, s2
    beq     zero, t1, L_nt_end
    .endr
    MB_END L_nt
    MB_SNAP
L_nt_end:
    j       L_nt_end                /* 只在 beq 意外 taken 时到达（不该发生） */
