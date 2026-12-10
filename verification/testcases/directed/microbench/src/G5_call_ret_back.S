/* G5_call_ret_back.S — G4 的变体：把被调函数放在**循环之前**（jal 变为后向）
 *
 * 目的：判别 G4 的"回边条件分支 100% 预测错"是否与跳转**方向/目标区域**有关。
 *   - G5 与 G4 唯一差别 = jal 的方向（后向 vs 前向）与目标地址范围；
 *   - 若 G5 仍 ≈10.7 拍且 cond_mispred ≈ 100% ⇒ 病理是"循环体内含 call"本身
 *     （与方向无关），属 BPU 预测器/历史更新问题；
 *   - 若 G5 ≈ E2 的 4.33 拍 ⇒ 病理只在前向跳转/目标行上（I-cache way、uBTB 行冲突类）。
 */
#include "mb_common.h"

    MB_HEAD
    jal     zero, L_entry           /* 跳过被调函数（只执行一次） */
gfn5:
    ret
L_entry:

    MB_LOOP L_cr5
    .rept 3
    add     t0, s1, s2
    add     t2, s1, s2
    add     t3, s1, s2
    add     t4, s1, s2
    .endr
    jal     ra, gfn5                /* 后向 call */
    MB_END L_cr5

    MB_SNAP
