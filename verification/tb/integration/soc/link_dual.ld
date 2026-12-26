/* link_dual.ld — dual.S 的两入口地址图
 *
 * 核 0 → 0x8000_0000，核 1 → 0x8000_2000（pad_core(x)_rvba）。
 * 栈放在 0x8003_0000/0x8003_4000，避开 tohost 0x8000_1000 与代码区。
 */
OUTPUT_ARCH(riscv)
ENTRY(_start0)

SECTIONS
{
  . = 0x80000000;
  .text0 : { *(.text0) *(.text0.*) }

  . = 0x80002000;
  .text1 : { *(.text1) *(.text1.*) }

  . = 0x80020000;
  .data  : { *(.data) *(.rodata) *(.sdata) *(.sbss) }
  .bss   : { *(.bss) *(.sbss) *(COMMON) }

  _stack_top0 = 0x80030000;
  _stack_top1 = 0x80034000;

  /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.note*) }
}
