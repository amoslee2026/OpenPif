/* m4_mhartid 链接脚本：单 hart 镜像，基址 0x8000_0000。 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text*) }
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;

  /* signature：6 × 64 bit = 48 B（NC 的 TEST_OBS 窗口内） */
  begin_signature = 0x80002000;
  end_signature   = 0x80002080;   /* 32 × 32 bit = 128 B */

  tohost   = 0x80001000;
  fromhost = 0x80001008;
}
