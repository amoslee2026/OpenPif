/* m3_cmo_addr 链接脚本：程序基址 0x8000_0000（M2/M3 复位向量）。
 * tohost = 0x8000_1000（Device/NC 页，harness 监视）；本用例不用 signature。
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

tohost = 0x80001000;
fromhost = 0x80001008;
