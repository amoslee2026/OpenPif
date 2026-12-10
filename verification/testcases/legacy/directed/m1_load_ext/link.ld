/* m1_load_ext 链接脚本：程序基址 0x8000_0000（复位向量）。
 *   0x8000_0800 测试数据（1 个 64-bit 图案）
 *   0x80002000 signature（6×8B = 48B；harness 默认按 128B 导出）
 *   0x80001000 tohost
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
