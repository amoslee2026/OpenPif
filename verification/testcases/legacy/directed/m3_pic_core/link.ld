/* m3_pic_core 链接脚本：单 hart、基址 0x8000_0000。 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text*) }
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;

  /* signature 0x80002000..0x8000_107F（32 × 32 bit = 128 B，NC 窗口内） */
  begin_signature = 0x80002000;
  end_signature   = 0x80002080;

  tohost   = 0x80001000;
  fromhost = 0x80001008;
}
