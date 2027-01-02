/* m5_cmo_mp 链接脚本：4 个 hart 共用同一镜像，基址 0x8000_0000。
 * .cmo 段（共享代码桩 + 每 hart 数据区）固定在 0x8000_4000——它落在
 * openpif_pma_sh() 的 shareable 窗口内（0x8000_0000..0x87FF_FFFF）、非 NC、非 SO，
 * 因此真正参与硬件一致性，是「跨核自修改代码」的被测对象。
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text*) }
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;

  . = 0x80004000;
  .cmo : { *(.cmo) }
  ASSERT(code_buf == 0x80004000, "m5_cmo_mp: code_buf 必须在 0x8000_4000")
  ASSERT(data_area == 0x80004200, "m5_cmo_mp: data_area 必须在 0x8000_4200")

  begin_signature = 0x80002000;
  end_signature   = 0x80002080;
  tohost   = 0x80001000;
  fromhost = 0x80001008;
}
