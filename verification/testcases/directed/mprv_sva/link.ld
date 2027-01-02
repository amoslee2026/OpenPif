/* mprv_sva/link.ld — 独立定向用例的链接脚本（同 core harness 约定）
 *   0x8000_0000  程序/数据（< 4 KiB）
 *   0x8000_1000  tohost（sysmap 段 0 = Device/NC，写 1 = PASS）
 *   0x8000_2000  signature（DRAM）
 *   0x8000_3000  普通 DRAM 读写自检暂存
 *   0x8000_9000  数据页 0（VA 0x4000_0000 的翻译目标）
 *   0x8000_A000  数据页 1（VA 0x4000_1000）
 *   0x8000_B000  数据页 2（VA 0x4000_2000，PTE 带 U=1，S 态负向用例）
 *   0x8000_C000  Sv39 根表 / 0x8000_D000 一级 / 0x8000_E000 零级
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
