/* OPENPIF bare-metal CoreMark startup with PMU programming (pmu_prof).
 *
 * 与 models/model_v2/cmd/coremark/port/crt0.S 相同的启动约定（sp/gp/.bss/main/tohost），
 * 差别只有：在**第一条指令**就编程 8 个 mhpmevent3..10 并清 mcountinhibit，
 * 让 PMU 从复位后最早的时刻开始计数（TB 旁路计数从 cycle 0 起，两者只差
 * 这几条 csrw 的拍数）。
 *
 * 事件选择（编号见 rtl/core/openpif_pmu_evt.sv 文件头 / spec/ip/pmu.md §4.4）。
 * **0x02 L1I miss 排第一**：它最容易被"复位 → mhpmevent 生效"之间的前端投机取指
 * 拉开窗口差，最先编程能把盲区压到最小。
 *
 *   mhpmcounter3  = 0x02 L1I miss
 *   mhpmcounter4  = 0x0D L1D load miss
 *   mhpmcounter5  = 0x33 IQ empty
 *   mhpmcounter6  = 0x35 load-use 停顿拍
 *   mhpmcounter7  = 0x27 前端停顿拍
 *   mhpmcounter8  = 0x28 后端停顿拍
 *   mhpmcounter9  = 0x06 条件分支预测错
 *   mhpmcounter10 = 0x37 mispredict redirect（仅 SRC_MISP）
 *
 * 另外把"PMU 生效拍"的 mcycle 存进 .data 的 pmu_t_prog：复位→生效经过的拍数
 * = PMU 窗口相对 TB（cycle 0）的漏计上界，供 utils/pmu_prof.py 算预算。
 */
    .equ CSR_MCOUNTINHIBIT, 0x320
    .equ CSR_MHPMEVENT3,    0x323
    .equ CSR_MHPMEVENT4,    0x324
    .equ CSR_MHPMEVENT5,    0x325
    .equ CSR_MHPMEVENT6,    0x326
    .equ CSR_MHPMEVENT7,    0x327
    .equ CSR_MHPMEVENT8,    0x328
    .equ CSR_MHPMEVENT9,    0x329
    .equ CSR_MHPMEVENT10,   0x32A

    .section .text.init, "ax", @progbits
    .globl  _start
    .type   _start, @function
_start:
    /* PMU 编程 + 使能 + 记录生效拍（实现在 src/pmu_hooks.c: pmu_arm()）。
     * 只占 1 条 jal：CoreMark 的函数地址与 golden 只差 4 B，取指/BPU 索引
     * 基本一致，i10 拍数仍可与 1,771,111 基线对照。 */
    jal     ra, pmu_arm

    .option push
    .option norelax
    la      sp, _stack_top
    la      gp, __global_pointer$
    .option pop

    la      t0, __bss_start
    la      t1, __bss_end
1:  bgeu    t0, t1, 2f
    sd      zero, 0(t0)
    addi    t0, t0, 8
    j       1b
2:
    call    main

    /* main() returned: no tohost write seen -> report failure. */
    li      t0, 0x80001000
    sw      zero, 0(t0)
3:  j       3b
    .size   _start, . - _start
