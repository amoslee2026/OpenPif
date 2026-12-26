/* N2_mac_indep.S — 能力微基准 N2：XTheadMac **无依赖**吞吐（N 的对照）
 *
 * 每迭代 32 条 `th.mula`，rd 在 t0..t3 之间轮转（4 条独立链，链内距离 4 ⇒ 大于
 * 3 级乘法的写回距离，不构成相关）。P4 只有 1 个 MDU 发射口 ⇒ 结构上限 1 mac/拍。
 *
 *   cyc/mac ≈ 1.0 ⇒ 吞吐打满（与 N 同值即说明「累加相关」不再加拍）
 *   cyc/mac > 1.2 ⇒ 发射口/流水吞吐问题（与累加相关性无关）
 */
#include "mb_common.h"

    .macro TH_MULA rd, rs1, rs2
    .word (0x0b | ((\rd) << 7) | (1 << 12) | ((\rs1) << 15) | \
           ((\rs2) << 20) | (0x10 << 25))
    .endm

    MB_HEAD
    li      t0, 0x400000
    csrs    0x7c0, t0
    li      t0, 0
    li      t1, 0
    li      t2, 0
    li      t3, 0

    MB_LOOP L_mac_ind
    .rept 8
    TH_MULA 5,  9, 18
    TH_MULA 6,  9, 18
    TH_MULA 7,  9, 18
    TH_MULA 28, 9, 18
    .endr
    MB_END L_mac_ind

    MB_SNAP
