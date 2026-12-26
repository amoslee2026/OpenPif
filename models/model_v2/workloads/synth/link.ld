/* Synthetic workload link map: same image base as CoreMark, but the .bss is
 * pushed above tohost (0x8000_1000) so the crt0 zero-fill does not write the
 * MMIO tohost register (which the model treats as program exit). */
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

  /* Skip the tohost/fromhost MMIO window. */
  .bss 0x80008000 : {
    __bss_start = .;
    *(.sbss .sbss.*)
    *(.bss .bss.*)
    *(COMMON)
    . = ALIGN(16);
    __bss_end = .;
  } > RAM

  __global_pointer$ = . + 0x800;
  . = ALIGN(16);
  . += 0x10000;
  _stack_top = .;

  tohost   = 0x80001000;
  fromhost = 0x80001008;

  /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
}
