/* link_legacy.ld — 旧定向语料里没有自带 link.ld 的用例（如 m5_coproc）的兜底链接脚本。
 *
 * 约定与 OPENPIF core harness 一致（utils/regress_legacy.sh 用 -T 本文件）：
 *   0x8000_0000  程序/数据
 *   0x8000_1000  tohost（sysmap 段 0 = Device/NC，写 1 = PASS）
 *   0x8000_2000  signature（用例自检/证据区，cacheable DRAM）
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
  end_signature   = 0x80002080;

  tohost   = 0x80001000;
  fromhost = 0x80001008;

  /DISCARD/ : { *(.riscv.attributes) *(.comment) *(.note*) *(.eh_frame*) }
}
