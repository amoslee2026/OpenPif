/* m3_fencei_selfmod 链接脚本：程序基址 0x8000_0000（复位向量）。 */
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

/* HTIF 符号：tohost/fromhost 与 harness 一致（^0x80001000） */
/* riscv-tests 约定符号：+signature= 据此确定 dump 区间 */
begin_signature = 0x80002000;
end_signature = 0x80002080;   /* 16×8B = 128B，与 build.sh 的 --sig-range 一致 */

tohost = 0x80001000;
fromhost = 0x80001008;
