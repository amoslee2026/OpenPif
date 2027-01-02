/* OPENPIF bare-metal CoreMark link map.
 * Image at 0x8000_0000.  tohost (0x8000_1000) and the UART (0x1000_0000)
 * are MMIO registers intercepted by the model; the image is free to span
 * 0x8000_1000 because tohost is write-only in the model.
 */
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
  RAM (rwx) : ORIGIN = 0x80000000, LENGTH = 64M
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
  . = ALIGN(16);
  . += 0x10000;              /* 64 KiB stack */
  _stack_top = .;

  /* HTIF anchors for spike (the model intercepts these addresses instead). */
  tohost   = 0x80001000;
  fromhost = 0x80001008;

  /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
}
