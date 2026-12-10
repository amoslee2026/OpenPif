/* m5_pmu 链接脚本：
 *   .text 0x8000_0000 起（单段裸机程序；MUST < 0x1000 —— 0x80002000 起是
 *   signature，0x80001000 是 tohost）。
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text) }

  /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.note*) }

  ASSERT(SIZEOF(.text) <= 0x1000, "m5_pmu: .text 超过 4 KiB（会撞上 signature）")
}

begin_signature = 0x80002000;
end_signature   = 0x80002080;   /* 32 × 32 bit = 128 B */

tohost   = 0x80001000;
fromhost = 0x80001008;
