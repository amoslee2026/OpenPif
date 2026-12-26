/* m5_bpu 链接脚本：程序基址 0x8000_0000（复位向量）。
 * 布局与 harness / ISS 约定一致：
 *   0x80002000 signature（32×32bit = 128B，对应 harness --sig-size 0x80）
 *   0x80001000 tohost
 * 导出 begin_signature/end_signature/tohost 符号，ISS 无需显式 --sig-range。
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
