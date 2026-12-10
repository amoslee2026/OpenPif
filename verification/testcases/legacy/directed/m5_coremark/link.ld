MEMORY
{
  RAM (RWX) : ORIGIN = 0x80000000, LENGTH = 0x000FF000
}
__stack_top = 0x800FF000;   /* harness RAM = 1 MiB（0x8000_0000..0x8010_0000）*/
SECTIONS
{
  .text   : { *(.text.start) *(.text*) } > RAM
  .rodata : { *(.rodata*) *(.srodata*) } > RAM
  .data   : { *(.data*) *(.sdata*) } > RAM
  .bss    : { __bss_start = .; *(.bss*) *(COMMON) *(.sbss*) . = ALIGN(8); __bss_end = .; } > RAM
}
