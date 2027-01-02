// CoreMark 移植胶水（本用例专用）：把官方 portme 的外部依赖收敛到文件内。
//   * sim_end()  -> 写 harness 的 tohost（0x80001000，写 1 = PASS）
//   * uart 输出  -> 写 RAM 顶端 scratch（**不要**用 0x8000_3xxx：那是 .data/.bss 生长区）
//   * get_vtimer -> 读 CSR time（harness 的 mtime）
#include <stdint.h>
#include "core_portme.h"

#define TOHOST_ADDR   (*(volatile uint32_t *)0x80001000u)
#define UART_TX_ADDR  (*(volatile uint32_t *)0x800FE000u)

// @spec-why 退出码必须编码 CRC 结果（2026-11-16）：旧实现无条件写 1，程序跑飞也算 PASS。
//   `code = total_errors==0 ? 1 : (1<<16)|err`，harness 只有看到低 32 位 == 1 才判 PASS。
void sim_end_code(int code) { TOHOST_ADDR = (uint32_t)code; }
void sim_end(void) { sim_end_code(1); }

int uart_putchar(int c) { UART_TX_ADDR = (uint32_t)(c & 0xff); return c; }

unsigned int get_vtimer(void) {
  unsigned int v;
  __asm__ volatile ("csrr %0, time" : "=r"(v));
  return v;
}

// ============================================================================
// newlib 系统调用桩（2026-11-16 新增，根因证据见 plan/done/ticket_cm_err_01.md）
//
// 上游 core_main.c 直接调用 `printf` ⇒ 链接 newlib stdio ⇒ `_write`/`_fstat` 走
// **`ecall` 系统调用**。本环境没有 trap 处理程序（mtvec 未设），ecall 于是触发
// 异常并跳到 0，随后出现 `MEMERR dmem address out of RAM 0x0 we=0`
// （实测 last_retire_pc=0x8000e0d2 = `_fstat` 的 ecall 前一条）。
//
// 因此必须自己实现这些桩，把输出接回 uart_putchar，彻底避免 ecall。
// ============================================================================
struct stat;                      /* 避免拉入完整 newlib 头 */
typedef unsigned long size_t_glue;

int _write(int fd, const void *buf, int len) {
  (void)fd;
  const unsigned char *p = (const unsigned char *)buf;
  for (int i = 0; i < len; ++i) uart_putchar((int)p[i]);
  return len;
}
int _read(int fd, void *buf, int len) { (void)fd; (void)buf; (void)len; return 0; }
int _close(int fd) { (void)fd; return -1; }
int _fstat(int fd, void *st) {
  (void)fd;
  /* newlib 只看 st_mode 的字符设备位；写 0x2000（S_IFCHR）即可 */
  if (st) ((unsigned int *)st)[2] = 0x2000u;
  return 0;
}
int _isatty(int fd) { (void)fd; return 1; }
int _lseek(int fd, int off, int whence) { (void)fd; (void)off; (void)whence; return 0; }

/* printf 可能用到堆：给一块固定 8 KiB 静态堆（RAM 1 MiB，够用；不依赖 newlib 的 sbrk） */
static unsigned char glue_heap[8192];
static size_t_glue glue_heap_off = 0;
void *_sbrk(int incr) {
  if (glue_heap_off + (size_t_glue)incr > sizeof(glue_heap)) return (void *)-1;
  void *old = &glue_heap[glue_heap_off];
  glue_heap_off += (size_t_glue)incr;
  return old;
}
