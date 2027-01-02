/* G4_call_ret_sparse.S — 能力微基准 G4：稀疏 call/ret（每迭代 1 组，真实代码密度）
 *
 * G 是"背靠背 taken 分支"的极端场景（8 组/pair 连发），代价被 taken 分支密度主导，
 * 看不出 ret 自身的代价。G4 把 call/ret 摊到 15 条指令里（≈ 编译后代码的 call 密度），
 * 于是 cyc/iter 直接就是"1 个 call/ret 对 + 13 条 ALU + 1 条循环 taken"的总价：
 *   与 E2（13 条 ALU + 1 条 taken，实测拍数）对比，差值 = 多出的那 1 条 taken（ret）
 *   的边际代价 ⇒ 这才是"ret 未被预测"值多少拍的量度。
 */
#include "mb_common.h"

    MB_HEAD

    MB_LOOP L_cr4
    .rept 3
    add     t0, s1, s2
    add     t2, s1, s2
    add     t3, s1, s2
    add     t4, s1, s2
    .endr
    jal     ra, gfn4
    MB_END L_cr4

    MB_SNAP

    .align 2
gfn4:
    ret
