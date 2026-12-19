/* access_fault/link.ld — 独立定向用例的链接脚本（同 core harness 约定）
 *   0x8000_0000  程序/数据
 *   0x8000_1000  tohost（sysmap 段 0 = Device/NC，写 1 = PASS）
 *   0x8000_2000  signature（DRAM；w0=mcause，w1=mepc，w2=mtval，w3=trap 次数）
 *   0x8000_3000  普通 DRAM 读写自检用的暂存
 *   0x2000_0000  访问故障地址（不在任何 sysmap 段 ⇒ Device/NC，TB 越界 ⇒ SLVERR）
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text.init) *(.text*) }
  .rodata : { *(.rodata*) }
  .data : { *(.data*) *(.sdata*) }
  .bss : { *(.bss*) *(COMMON) }
  _end = .;

  begin_signature = 0x80002000;
  end_signature   = 0x80002020;

  tohost   = 0x80001000;
  fromhost = 0x80001008;

  /DISCARD/ : { *(.riscv.attributes) *(.comment) *(.note*) *(.eh_frame*) }
}
