/* pmu_hooks.c — CoreMark 运行期间的 PMU 抓取（pmu_prof 测试程序）
 *
 * 通过链接期 `-Wl,--wrap=start_time,--wrap=stop_time,--wrap=portable_fini`
 * 在不改 CoreMark 源码/端口源码语义的前提下挂三个钩子：
 *
 *   __wrap_start_time    : 进 CoreMark 计时窗口前抓快照（pre）存 .bss
 *   __wrap_stop_time     : 出 CoreMark 计时窗口后抓快照（stop）存 .bss
 *   __wrap_portable_fini : 抓总快照（fin）后把三组 + 窗口值**一次性**写 Device 页，
 *                          再写 tohost
 *
 * 为什么三组都在最后写：快照地址 0x8000_1800 落在 CoreMark 的 core_matrix 函数体上
 * （sysmap 段 0 的 4 KB IO/uncached 页），中途写会破坏还在跑的矩阵代码；到
 * portable_fini（报告已打印、矩阵函数不会再执行）才写，既拿到 Device 直达 AXI 的
 * 可观测性，又把对被测程序的影响限制在尾声（≈35 条 store + 35 条 load）。
 *
 * 口径：
 *   - 整轮 fin          ↔ TB 探针（TB 从 cycle 0 计到 tohost 冻结）
 *   - 计时窗口 stop-pre ↔ CoreMark 自己的 cycles / retired
 *   - 前导漏计上界 t_prog = crt0 记录的"复位→mhpmevent 生效"拍数（.data 变量）
 *
 * 落盘布局（每项 8 B，顺序 `mcycle, minstret, hpm3..10`）：
 *   +0x000 pre   +0x080 stop   +0x100 fin
 *   +0x180 stop-pre mcycle / CoreMark cm_cycles / cm_instr
 *   +0x1A0 t_prog
 *
 * @spec-ref spec/ip/pmu.md §7
 */
#include "coremark.h"
#include "core_portme.h"

#define PMU_DUMP_BASE   ((volatile unsigned long long *)0x80001800UL)
#define PMU_STRIDE      0x10u   /* 每个快照 16 个 64-bit 字（10 有效） */

typedef unsigned long long u64;

/* crt0 写入（PMU 生效拍的 mcycle）。必须放 .data：crt0 在 .bss 清零之前写它。 */
__attribute__((used, section(".data"))) volatile u64 pmu_t_prog = 0;

/* core_portme.c 的窗口端点（全局符号） */
extern volatile u64 g_start_cycle;
extern volatile u64 g_stop_cycle;
extern volatile u64 g_start_instret;
extern volatile u64 g_stop_instret;

extern void __real_start_time(void);
extern void __real_stop_time(void);
extern void __real_portable_fini(core_portable *p);

/* crt0 在最开始 `jal ra, pmu_arm` 调用：把 8 个事件写进 mhpmevent3..10、
 * 清 mcountinhibit，并把"PMU 生效拍"的 mcycle 记进 pmu_t_prog（crt0 之后会清
 * .bss，所以 pmu_t_prog 必须在 .data）。此时 sp/gp 还没建立，因此：
 *   - 函数是叶子、不碰栈（无 prologue）；
 *   - pmu_t_prog 的地址用 norelax 的 `la`（PC 相对），不走 gp。 */
void __attribute__((used, noinline)) pmu_arm(void)
{
    __asm__ volatile(
        "li   t0, 0x02\n\t"
        "csrw 0x323, t0\n\t"     /* hpm3  = L1I miss（最先编程） */
        "li   t0, 0x0D\n\t"
        "csrw 0x324, t0\n\t"     /* hpm4  = L1D load miss */
        "li   t0, 0x33\n\t"
        "csrw 0x325, t0\n\t"     /* hpm5  = IQ empty */
        "li   t0, 0x35\n\t"
        "csrw 0x326, t0\n\t"     /* hpm6  = load-use */
        "li   t0, 0x27\n\t"
        "csrw 0x327, t0\n\t"     /* hpm7  = FE stall */
        "li   t0, 0x28\n\t"
        "csrw 0x328, t0\n\t"     /* hpm8  = BE stall */
        "li   t0, 0x06\n\t"
        "csrw 0x329, t0\n\t"     /* hpm9  = 条件分支预测错 */
        "li   t0, 0x37\n\t"
        "csrw 0x32A, t0\n\t"     /* hpm10 = mispredict redirect */
        "csrw 0x320, zero\n\t"   /* 放行 MCY/MIR/MHPM3..10 */
        ".option push\n\t"
        ".option norelax\n\t"
        "la   t1, pmu_t_prog\n\t"
        ".option pop\n\t"
        "csrr t2, mcycle\n\t"
        "sd   t2, 0(t1)\n\t"
        ::: "t0", "t1", "t2", "memory");
}

static u64 pre_s[10], stop_s[10], fin_s[10];
static u64 win_s[3];

/* ---- CSR 读（RV64：寄存器天然 64 bit）--------------------------------- */
#define RD_CSR(fn, csr)                                                    \
    static inline u64 fn(void)                                             \
    {                                                                      \
        u64 v;                                                             \
        __asm__ volatile("csrr %0, " #csr : "=r"(v));                      \
        return v;                                                          \
    }

RD_CSR(rd_mcycle,   0xc00)
RD_CSR(rd_minstret, 0xc02)
RD_CSR(rd_hpm3,     0xb03)
RD_CSR(rd_hpm4,     0xb04)
RD_CSR(rd_hpm5,     0xb05)
RD_CSR(rd_hpm6,     0xb06)
RD_CSR(rd_hpm7,     0xb07)
RD_CSR(rd_hpm8,     0xb08)
RD_CSR(rd_hpm9,     0xb09)
RD_CSR(rd_hpm10,    0xb0a)

static void wr_mcountinhibit(u64 v)
{
    __asm__ volatile("csrw 0x320, %0" ::"r"(v));
}

static void snap(u64 *d)
{
    d[0] = rd_mcycle();
    d[1] = rd_minstret();
    d[2] = rd_hpm3();
    d[3] = rd_hpm4();
    d[4] = rd_hpm5();
    d[5] = rd_hpm6();
    d[6] = rd_hpm7();
    d[7] = rd_hpm8();
    d[8] = rd_hpm9();
    d[9] = rd_hpm10();
}

static void store_dump(void)
{
    for (unsigned i = 0; i < 10; i++) {
        PMU_DUMP_BASE[i]                  = pre_s[i];
        PMU_DUMP_BASE[PMU_STRIDE + i]     = stop_s[i];
        PMU_DUMP_BASE[2 * PMU_STRIDE + i] = fin_s[i];
    }
    PMU_DUMP_BASE[3 * PMU_STRIDE + 0] = win_s[0];
    PMU_DUMP_BASE[3 * PMU_STRIDE + 1] = win_s[1];
    PMU_DUMP_BASE[3 * PMU_STRIDE + 2] = win_s[2];
    PMU_DUMP_BASE[3 * PMU_STRIDE + 4] = pmu_t_prog;   /* +0x1A0 */
}

/* ---- 钩子 ------------------------------------------------------------- */
void __wrap_start_time(void)
{
    snap(pre_s);              /* 不属于 CoreMark 计时窗口（real start_time 在其后） */
    __real_start_time();
}

void __wrap_stop_time(void)
{
    __real_stop_time();
    snap(stop_s);
    win_s[0] = stop_s[0] - pre_s[0];
    win_s[1] = g_stop_cycle - g_start_cycle;
    win_s[2] = g_stop_instret - g_start_instret;
}

void __wrap_portable_fini(core_portable *p)
{
    snap(fin_s);              /* 总窗口：复位后 → tohost 前最后一条可观测点 */
    wr_mcountinhibit(0x7ff);  /* 冻结（落盘不再影响任何被记录值） */
    store_dump();             /* 尾声唯一工作：35 条 store 到 Device 页 */
    __real_portable_fini(p);  /* 写 tohost = ITERATIONS+1，TB 在此冻结 */

    /* 绝不能再写 0x8000_1000：CoreMark 的 main() 返回后 crt0 会写 0 报告失败，
     * 与 tohost 写同地址，可能在 store queue 里被合并成"最后一次写"（实测
     * 0xb 被 0 覆盖 → TB 判 tohost=0）。这里停住，保证 last store = tohost。 */
    for (;;)
        __asm__ volatile("" ::: "memory");
}
