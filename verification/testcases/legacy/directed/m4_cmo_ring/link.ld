/* m4_cmo_ring 链接脚本：2 个 hart 共用同一镜像，基址 0x8000_0000。 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text*) }
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;

  /* signature：32 × 32 bit = 128 B，落在 NC 的 TEST_OBS 窗口（见 .S 文件头） */
  begin_signature = 0x80002000;
  end_signature   = 0x80002080;

  tohost   = 0x80001000;
  fromhost = 0x80001008;
}
