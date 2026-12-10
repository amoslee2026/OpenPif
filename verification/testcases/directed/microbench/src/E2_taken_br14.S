/* E2_taken_br14.S — 能力微基准 E2：低密度 taken 分支（每 14 条一条）
 *
 * 与 E（每 6 条一条 taken）配对，用来**分离"每条 taken 分支的固定气泡"**：
 *   迭代体 = 12 条独立 add + addi + 1 条 taken `bnez` = 14 条指令，13 条 ALU。
 *   ALU 口下限 = 13/3 = 4.33 拍；若实测 ≈4.4 ⇒ taken 分支气泡可忽略（与 E 矛盾时
 *   说明 E 的额外拍数来自分支密度而非固定代价）；若 ≈5.7–6 ⇒ 每条 taken 分支
 *   固定多付 ~1.3–1.7 拍。
 */
#include "mb_common.h"

    MB_HEAD
    li      t5, REP
L_br2:
    .rept 3
    add     t0, s1, s2
    add     t2, s1, s2
    add     t3, s1, s2
    add     t4, s1, s2
    .endr
    addi    t5, t5, -1
    bnez    t5, L_br2

    MB_SNAP
