/* G_call_ret.S — 能力微基准 G：call/ret 链（RAS 有效性 —— 直接测代价，不看 pred_target）
 *
 * 每次外层迭代 8 组 `jal ra, gfn` → `gfn: ret`：RAS 深度稳定（每次只有 1 层在飞），
 * jal 目标恒定、ret 目标在同一迭代内轮转 8 个不同返回点。
 * 判据（用户 2026-11-25 定）：RAS 正常 ⇒ **2–4 拍/pair**（无 recovery）；
 * ≈10+ 拍/pair ⇒ ret 未被预测（每次 ret 都 flush 重取），才是 RAS 失效的证据。
 *
 * 口径提醒：不要用 `[cat] ret_tgt`（= `bpu_e1_meta[].pred_target` 单值 vs 实际目标）
 * 判断"目标对错"——该字段存 F3 定案目标，单值比较 100% 不等是**统计假象**
 * （spec/ip/pmu.md §4.4 `0x1B` 行 / I-187）。本 kernel 只用**拍数**做判据。
 */
#include "mb_common.h"

    MB_HEAD

    MB_LOOP L_cr
    .rept 8
    jal     ra, gfn
    .endr
    MB_END L_cr

    MB_SNAP

    .align 2
gfn:
    ret
