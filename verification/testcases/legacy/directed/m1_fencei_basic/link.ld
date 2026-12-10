/* m5_bus_mlp 链接脚本：4 hart 共用同一镜像，基址 0x8000_0000。
   图案表 MUST 落在 cacheable 窗口 ≥ 0x8000_3000（TEST_OBS 是 NC 窗口），
   本用例取 0x8000_4000，并按 64 B 行对齐（每 hart 2 行 × 64 B）。 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text*) }

  . = 0x80004000;
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;

  /* signature / NC 观察窗口（0x80002000..0x8000_2FFF 是 PMA 的 NC 窗口） */
  begin_signature = 0x80002000;
  end_signature   = 0x80002080;

  tohost   = 0x80001000;
  fromhost = 0x80001008;
}
