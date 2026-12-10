/* m3_mmu_cov2 链接脚本：
 *   .text 0x8000_0000 起（代码 / signature 0x80002000 / tohost 0x80001000 /
 *   根页表 0x8000_4000 都在前 16 KB 内）。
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
