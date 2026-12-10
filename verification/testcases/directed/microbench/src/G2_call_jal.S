/* G2_call_jal.S — 能力微基准 G2：call/jal 链（G 的对照，**不经过 RAS**）
 *
 * 与 G 完全同形，只把"被调函数里的 ret"换成 `j`（jal x0）返回 ⇒ 两个 taken 分支
 * 都不依赖 RAS，只依赖 uBTB 的目标预测。
 *   - G ≈ G2  ⇒ call/ret 的代价就是"两条 taken 分支"的代价（RAS 正常）
 *   - G >> G2 ⇒ 差的拍数就是 ret 未被预测的代价（RAS 失效的直接证据）
 */
#include "mb_common.h"

    MB_HEAD

    MB_LOOP L_cj
    jal     ra, g2f0
r0: jal     ra, g2f1
r1: jal     ra, g2f2
r2: jal     ra, g2f3
r3: jal     ra, g2f4
r4: jal     ra, g2f5
r5: jal     ra, g2f6
r6: jal     ra, g2f7
r7:
    MB_END L_cj

    MB_SNAP

    .align 2
g2f0: j     r0
g2f1: j     r1
g2f2: j     r2
g2f3: j     r3
g2f4: j     r4
g2f5: j     r5
g2f6: j     r6
g2f7: j     r7
