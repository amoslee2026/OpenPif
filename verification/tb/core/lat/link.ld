/* link.ld — mb_latency 的裸机布局
 *   .text 0x8000_0000（复位向量；含 0x2000 hot_loop / 0x4000 误预测目标 /
 *                      0x8000..0xF000 同 set 的 L1I 逐出行）
 *   .data 0x8001_0000（自指针 BUF 行；避开 tohost 4 KiB 页）
 */
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : {
    *(.text._start)
    *(.text*)
  }
  . = 0x80010000;
  .data : {
    *(.data*)
  }
  .bss (NOLOAD) : {
    *(.bss*)
    *(COMMON)
  }
  tohost = 0x80001000;
  /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.note*) }
}
