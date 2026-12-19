/* OPENPIF bare-metal CoreMark-Pro link map (16 MiB AXI RAM @0x8000_0000).
 * tohost (0x8000_1000) and UART (0x1000_0000) are MMIO intercepted by the TB;
 * ~2 MiB stack at top of RAM, _sbrk heap between bss and the stack reserve.
 */
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
  RAM (rwx) : ORIGIN = 0x80000000, LENGTH = 16M
}

SECTIONS
{
  .text : {
    *(.text.init)
    *(.text .text.*)
    *(.rodata .rodata.*)
    *(.srodata .srodata.*)
  } > RAM

  . = ALIGN(16);
  .data : {
    *(.data .data.*)
    *(.sdata .sdata.*)
  } > RAM

  . = ALIGN(16);
  __bss_start = .;
  .bss : {
    *(.sbss .sbss.*)
    *(.bss .bss.*)
    *(COMMON)
  } > RAM
  . = ALIGN(16);
  __bss_end = .;

  __global_pointer$ = . + 0x800;

  . = ALIGN(64);
  __heap_start = .;
  /* 2 MiB stack at top of RAM; heap grows up to the reserve. */
  __heap_end   = ORIGIN(RAM) + LENGTH(RAM) - 2M;
  _stack_top   = ORIGIN(RAM) + LENGTH(RAM);

  /* HTIF anchors (TB intercepts the fixed addresses above instead). */
  tohost   = 0x80001000;
  fromhost = 0x80001008;

  /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
}
