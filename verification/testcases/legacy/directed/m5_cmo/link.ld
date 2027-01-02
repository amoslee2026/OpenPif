/* m5_cmo 链接脚本：程序基址 0x8000_0000（复位向量）。
 * signature 0x80002000（16×64 bit = 128 B）、tohost 0x80001000 由程序绝对
 * 寻址。.text + .data 必须留在 0x8000_0000..0x8000_0FFF（不能压到 signature）；
 * 段 10 的 Sv39 页表单独放到 0x8000_4000 的 .pgt 段（4 KB 对齐）。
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
  ASSERT(_end <= 0x80002000, "m5_cmo: .text+.data 越过了 signature 区 (0x80002000)")

  . = 0x80004000;
  .pgt : { *(.pgt) }

  /* HTIF 符号：Spike/ISS 需要 tohost/fromhost 才能退出并导出 signature */
  begin_signature = 0x80002000;
  end_signature = 0x80002080;
  tohost = 0x80001000;
  fromhost = 0x80001008;
}
