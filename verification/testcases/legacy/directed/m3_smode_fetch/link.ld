/* m3_smode_fetch 链接脚本：
 *   .text 0x8000_0000 起（代码 / signature 0x80002000 / tohost 0x80001000 /
 *   根表 0x8000_4000 / 一级表 0x8000_5000 / 二级表 0x8000_6000 /
 *   零级表 0x8000_7000 / 数据页 0x8000_8000 都在前 64 KB 内）。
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
}

begin_signature = 0x80002000;
end_signature = 0x80002080;

tohost = 0x80001000;
fromhost = 0x80001008;
