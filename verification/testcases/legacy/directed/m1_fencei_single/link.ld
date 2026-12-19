/* m1_fencei_single 链接脚本：程序基址 0x8000_0000（复位向量）；
   签名区/tohost 与 harness 常量一致（0x80002000 / 0x80001000）。 */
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

/* riscv-tests / Spike 约定符号（本用例单 hart，且不写 .data，故只做地址声明） */
begin_signature = 0x80002000;
end_signature   = 0x80002020;   /* 4 × 8 B（sig0..sig3），比用例实际使用的 3 个字多留 1 个 */
tohost   = 0x80001000;
fromhost = 0x80001008;
