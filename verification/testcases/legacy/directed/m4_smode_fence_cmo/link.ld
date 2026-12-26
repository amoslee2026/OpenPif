/* m4_smode_fence_cmo 链接脚本：4 个 hart 共用同一镜像，基址 0x8000_0000。 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text*) }
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;

  /* 4 个槽位 + 主核自检字（都在 NC 的 TEST_OBS 窗口里；见 .S 文件头） */
  begin_signature = 0x80002000;
  end_signature   = 0x80002080;   /* 32 × 32 bit = 128 B */

  tohost   = 0x80001000;
  fromhost = 0x80001008;
}
