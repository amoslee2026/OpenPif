/* pbmt_rsv/link.ld — 独立定向用例的链接脚本（同 core harness 约定）
 *   0x8000_0000  程序/数据
 *   0x8000_1000  tohost（sysmap 段 0 = Device/NC，写 1 = PASS）
 *   0x8000_2000  trap 记录（6 笔 mcause，8 B 一项）；0x8000_2040 = trap 计数
 *   0x8000_3000  MAGIC 数据页（随 ELF 预装到 AXI RAM —— PBMT=NC/IO 旁路读不走 L1D，
 *                必须从内存就能读到，运行时 sd 只会留在脏 cache line 里）
 *   0x8000_4xxx  根页表 / 0x8000_5000 L1 / 0x8000_6000 L0（运行时 M 态写）
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text.init) *(.text*) }
  .rodata : { *(.rodata*) }
  .data : { *(.data*) *(.sdata*) }

  . = 0x80003000;
  .magic : { *(.magic) }
  _end = .;

  begin_signature = 0x80002000;
  end_signature   = 0x80002050;

  tohost   = 0x80001000;
  fromhost = 0x80001008;

  /DISCARD/ : { *(.riscv.attributes) *(.comment) *(.note*) *(.eh_frame*) }
}
