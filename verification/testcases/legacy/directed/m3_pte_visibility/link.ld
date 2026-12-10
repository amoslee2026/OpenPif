/* m3_pte_visibility 链接脚本：
 *   .text 0x8000_0000 起（M/S 代码；MUST < 0x1000，见 ASSERT——0x80002000
 *   是 signature、0x80001000 是 tohost）。
 *   页表/数据页不在链接段里，由 .S 运行时写到固定 PA（0x8000_4000..0x8001_1FFF）。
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

  /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.note*) }

  ASSERT(SIZEOF(.text) <= 0x1000, "m3_pte_visibility: .text 超过 0x1000（会撞上 signature）")
}

begin_signature = 0x80002000;
end_signature   = 0x80002080;   /* 32 × 32 bit = 128 B */

tohost   = 0x80001000;
fromhost = 0x80001008;
