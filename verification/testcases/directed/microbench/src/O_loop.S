/* O_loop.S — 标定 kernel：空循环（每次迭代 = addi + taken bnez）
 *
 * 不是能力项，只用来标定"外层循环自身"的代价：报告里的 cyc/iter 已经用
 * 三点斜率消掉了常量开销，这里给出每迭代的**循环开销**绝对值，方便读者判断
 * 其它 kernel 的 body 占比（例如 C 的 32 条 load 里 2 条是循环开销 = 6%）。
 */
#include "mb_common.h"

    MB_HEAD

    MB_LOOP L_o
    nop
    MB_END L_o

    MB_SNAP
