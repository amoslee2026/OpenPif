/* mb_common.h — 能力微基准公共宏（各 kernel .S 用 #include "mb_common.h" 引入）
 *
 * 用法（每个 kernel 三个规模点：同一份 .S，只换 -DREP=N）：
 *
 *     #include "mb_common.h"
 *     MB_HEAD                       // 入口存根 + PMU 事件编程 + 寄存器初始化
 *     <prologue>                    // 例如 la s0, dbuf
 *     MB_LOOP Lname                 // li t5, REP ; Lname:
 *     <body>                        // 被测指令序列
 *     MB_END Lname                  // addi t5,-1 ; bnez t5, Lname
 *     MB_SNAP                       // 计数器快照 → tohost
 *
 * 计量口径（为什么用 3 个规模点而不是单点）：
 *   总拍数 = 常数开销（复位/取指填充/快照/tohost）+ REP × 每次迭代拍数。
 *   常数项在 (cycles_per_iter = Δcycles / ΔREP) 里**精确消掉**，所以不必手工
 *   扣 prologue；同时 3 点的线性度本身可验证"已进入稳态"。
 *
 * 计数器（全 64 位 CSR，M-mode 可读）：
 *   0x8000_1800 : mcycle
 *   0x8000_1808 : minstret
 *   0x8000_1810 : mhpmcounter3 = 0x37 mispredict redirect（架构误预测数）
 *   0x8000_1818 : mhpmcounter4 = 0x27 FE stall 拍
 *   0x8000_1820 : mhpmcounter5 = 0x28 BE stall 拍（分区非空无 grant）
 *   0x8000_1828 : mhpmcounter6 = 0x33 IQ empty 拍
 *   0x8000_1830 : mhpmcounter7 = 0x35 load-use stall 拍
 *   0x8000_1838 : mhpmcounter8 = 0x0D L1D load miss
 *   0x8000_1840 : mhpmcounter9 = 0x02 L1I miss
 *   0x8000_1848 : mhpmcounter10= 0x06 条件分支方向错
 *   （事件号与判据见 spec/ip/pmu.md §4.4；与 utils/pmu_prof.sh 同口径）
 */

    .equ MB_SNAP_BASE, 0x80001800
    .equ MB_TOHOST,    0x80001000

    .equ CSR_MCOUNTINHIBIT, 0x320
    .equ CSR_MHPMEVENT3,    0x323
    .equ CSR_MHPMEVENT10,   0x32A

    /* ---- 头部：入口存根 + 事件编程 + 常用寄存器初值 ---------------------- */
    .macro MB_HEAD
    .option norvc
    .section .text.entry, "ax", @progbits
    .globl  _boot
_boot:
    j       _start

    .section .text.init, "ax", @progbits
    .globl  _start
    .type   _start, @function
    .align  6
_start:
    /* PMU 事件选择（尽量早，让计数窗口覆盖整个 kernel） */
    li      t0, 0x37
    csrrw   zero, 0x323, t0          /* hpm3  = mispredict redirect */
    li      t0, 0x27
    csrrw   zero, 0x324, t0          /* hpm4  = FE stall 拍 */
    li      t0, 0x28
    csrrw   zero, 0x325, t0          /* hpm5  = BE stall 拍 */
    li      t0, 0x33
    csrrw   zero, 0x326, t0          /* hpm6  = IQ empty */
    li      t0, 0x35
    csrrw   zero, 0x327, t0          /* hpm7  = load-use stall */
    li      t0, 0x0D
    csrrw   zero, 0x328, t0          /* hpm8  = L1D load miss */
    li      t0, 0x02
    csrrw   zero, 0x329, t0          /* hpm9  = L1I miss */
    li      t0, 0x06
    csrrw   zero, 0x32A, t0          /* hpm10 = 条件分支方向错 */
    csrrw   zero, 0x320, zero        /* mcountinhibit = 0（放开 CY/IR/HPM3..10） */

    /* 常用初值：s1/s2 作 add 的独立源，t1 作"永远不相等"的比较对象 */
    li      s1, 0x1234
    li      s2, 0x5678
    li      t1, 1
    li      a2, 0
    .endm

    /* ---- 外层循环：t5 = REP（-DREP=N 注入），标签由参数给定 -------------- */
    .macro MB_LOOP tag
    li      t5, REP
\tag:
    .endm

    .macro MB_END tag
    addi    t5, t5, -1
    bnez    t5, \tag
    .endm

    /* ---- 收尾：计数器快照（UART 打印）+ tohost=1 -------------------------
     * 为什么走 UART 而不是 +dump 落内存：harness 的 +dump 会逐字扫 2M 个 DRAM
     * 字（每字 #1），比正常仿真慢两个数量级；UART 只多 ~173 次 NC store，
     * 且落在常数开销里（三点斜率精确消掉）。
     * 格式（一行，result.json 的 "uart" 字段）:
     *     MB:<10 个 16 位十六进制数，逗号分隔>\n
     *     顺序 = mcycle, minstret, mhpm3..mhpm10
     */
    .macro MB_SNAP
    li      t0, 0x10000000           /* UART (Device/NC) */
    li      a3, 77                   /* 'M' */
    sb      a3, 0(t0)
    li      a3, 66                   /* 'B' */
    sb      a3, 0(t0)
    li      a3, 58                   /* ':' */
    sb      a3, 0(t0)

    li      a4, MB_SNAP_BASE         /* 假内存暂存区：先写 10 个字，再统一打印 */
    csrrs   t1, 0xB00, zero          /* mcycle */
    sd      t1, 0(a4)
    csrrs   t1, 0xB02, zero          /* minstret */
    sd      t1, 8(a4)
    csrrs   t1, 0xB03, zero
    sd      t1, 16(a4)
    csrrs   t1, 0xB04, zero
    sd      t1, 24(a4)
    csrrs   t1, 0xB05, zero
    sd      t1, 32(a4)
    csrrs   t1, 0xB06, zero
    sd      t1, 40(a4)
    csrrs   t1, 0xB07, zero
    sd      t1, 48(a4)
    csrrs   t1, 0xB08, zero
    sd      t1, 56(a4)
    csrrs   t1, 0xB09, zero
    sd      t1, 64(a4)
    csrrs   t1, 0xB0A, zero
    sd      t1, 72(a4)

    li      t2, MB_SNAP_BASE
    li      t3, 10                   /* 10 个字 */
mb_word:
    ld      t1, 0(t2)
    li      t4, 60                   /* 16 个 nibble，高位先出 */
mb_nib:
    srl     a3, t1, t4
    andi    a3, a3, 0xf
    li      a5, 10
    blt     a3, a5, mb_dec
    addi    a3, a3, 87               /* 'a' - 10 */
    j       mb_put
mb_dec:
    addi    a3, a3, 48               /* '0' */
mb_put:
    sb      a3, 0(t0)
    addi    t4, t4, -4
    bgez    t4, mb_nib
    addi    t2, t2, 8
    addi    t3, t3, -1
    li      a3, 44                   /* ',' */
    beqz    t3, mb_eol
    sb      a3, 0(t0)
    j       mb_word
mb_eol:
    li      a3, 10                   /* '\n' */
    sb      a3, 0(t0)

    li      t0, MB_TOHOST
    li      t1, 1
    sd      t1, 0(t0)                /* tohost = 1 -> harness 判 pass */
mb_spin:
    j       mb_spin
    .endm
