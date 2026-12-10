/* link.ld — dual_core.S 的两入口地址图
 *
 * 两个 hart 从不同 PC 启动（TB 的 boot_pc_i），因此两段代码必须落在各自的固定地址：
 *   hart0 → 0x8000_0000，hart1 → 0x8000_2000。
 * .data 放在 0x8002_0000，避开微基准使用的可缓存行（0x8001_0200 / 0x8001_0400）。
 */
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

  /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.note*) }
}
