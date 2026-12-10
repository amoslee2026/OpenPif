/* m3_sum_udata 链接脚本：
 *   .text 0x8000_0000 起（代码 / signature 0x80002000 / tohost 0x80001000 /
 *   根表 0x8000_4000 / 一级表 0x8000_5000 / 二级表 0x8000_6000 /
 *   U=1 数据页 0x8000_9000，都在前 64 KB 内）。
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
