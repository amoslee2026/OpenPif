/* N_mac_acc.S — 能力微基准 N：XTheadMac **累加相关**依赖链（G-ISA-XA-2 判据）
 *
 * 每迭代 32 条同 rd 的 `th.mula t0,s1,s2`：rd 同时是累加源 ⇒ 构成 rd→rd 的
 * 依赖链（距离 1）。手册（R3S1 §3.2.1 / spec/ip/isa.md §2.7）承诺「累加数由
 * 前一条指令产生时 1 周期」，本核的实现 = IQ 累加数早唤醒（`MUL_ACC_WAKE`）+
 * `openpif_mul` 的 M1/E2 晚旁路 + `exec_top` 的 (7,1) 读口同拍前递。
 *
 *   cyc/mac ≈ 1.0  ⇒ 1 拍累加路径生效（`MUL_ACC_WAKE=1`，默认）
 *   cyc/mac ≈ 4.0  ⇒ 回退口径（`-DQY_MAC_ACC_WAKE_NO`：等 PRF 写回 + w4 前递）
 *
 * 反过来，**数值正确性**由 verification/testcases/legacy/directed/m3_xt_arith（连做 3 次
 * mula = rd + 3M 自检）与 reports/experiment/mac-wake-fix-20261202.md 锁住；
 * 本 kernel 只量代价。
 *
 * 编码说明：`-march=rv64imac` 的 binutils 不认 `th.mula`，用 .word 写死
 * （custom-0 / funct3=001 / funct7=010000 ⇒ 掩码 0xfe00_707f）。
 */
#include "mb_common.h"

    .macro TH_MULA rd, rs1, rs2
    .word (0x0b | ((\rd) << 7) | (1 << 12) | ((\rs1) << 15) | \
           ((\rs2) << 20) | (0x10 << 25))
    .endm

    MB_HEAD
    /* mxstatus.XUANTIEISAEE(bit22)：玄铁扩展门控，不开则 th.mula 非法指令 */
    li      t0, 0x400000
    csrs    0x7c0, t0
    li      t0, 0

    MB_LOOP L_mac_dep
    .rept 32
    TH_MULA 5, 9, 18            /* t0 = t0 + s1*s2（rd 即累加源） */
    .endr
    MB_END L_mac_dep

    MB_SNAP
