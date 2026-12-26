/* E_taken_br.S — 能力微基准 E：taken 分支密集（可预测）
 *
 * 循环体 = 4 条独立 add + 1 条 addi（计数）+ 1 条 taken `bnez` ⇒ **每 6 条指令
 * 一条 taken 分支**，且目标固定（同一循环头，uBTB 必命中）。
 * 设计意图：2 条 branch/拍解析 + taken 分支预测 ⇒ 每次迭代 ≤ 1–2 拍（IPC ≥ 3），
 * 判据下限是"近 1 条/拍"（cyc/迭代 ≤ 6，即 IPC ≥ 1）。
 * 若实测 ≈10 拍/迭代 ⇒ 每次 taken 分支都要 flush/重填（前端结构性缺陷）。
 */
#include "mb_common.h"

    MB_HEAD
    li      t5, REP
L_br:
    add     t0, s1, s2
    add     t2, s1, s2
    add     t3, s1, s2
    add     t4, s1, s2
    addi    t5, t5, -1
    bnez    t5, L_br                /* 每迭代 1 条 taken 分支 */

    MB_SNAP
