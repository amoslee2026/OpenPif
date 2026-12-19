/* m5_llp_win 链接脚本：2 个 hart 共用同一镜像，基址 0x8000_0000。
   与 m4_smp_basic 相同：signature 落在 NC 窗口 ①（跨核可见）。 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text*) }
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;

  begin_signature = 0x80002000;
  end_signature   = 0x80002080;   /* 32 × 32 bit = 128 B */

  tohost   = 0x80001000;
  fromhost = 0x80001008;
}
