/* ibuf_race 链接脚本
 *
 * 地址图刻意与官方 sleep 例的失败现场对齐：
 *   * 入口存根 0x8000_0000（ELF 首个 PT_LOAD ⇒ verification/tb/core 的装载基址）
 *   * trap 向量 **0x8000_00fc**（= I-198 失败的 pc）；该处第一条指令是 16 位 c.j，
 *     位于 32 B 取指行的最后一拍（行内偏移 0x1c）
 *   * 主程序 0x8000_2000（0x8000_1000 起的 4 KiB 是 sysmap 段 0 的 tohost IO 页，
 *     代码绝不能落在里面，否则取指会变成 Device 访问）
 */
OUTPUT_ARCH("riscv")
ENTRY(_boot)

MEMORY
{
  RAM (rwx) : ORIGIN = 0x80000000, LENGTH = 8M
}

SECTIONS
{
  .text.entry 0x80000000 : { KEEP(*(.text.entry)) } > RAM

  .text.trap 0x800000fc : { KEEP(*(.text.trap)) } > RAM

  .text 0x80002000 : {
    *(.text.init)
    *(.text .text.*)
    *(.rodata .rodata.*)
    *(.srodata .srodata.*)
  } > RAM

  . = ALIGN(16);
  .data : {
    *(.data .data.*)
    *(.sdata .sdata.*)
  } > RAM

  . = ALIGN(16);
  __bss_start = .;
  .bss : {
    *(.sbss .sbss.*)
    *(.bss .bss.*)
    *(COMMON)
  } > RAM
  . = ALIGN(16);
  __bss_end = .;

  __global_pointer$ = . + 0x800;
  . = ALIGN(16);
  . += 0x10000;               /* 64 KiB 栈（本用例不用栈，留出安全区）*/
  _stack_top = .;

  /* HTIF anchors（verification/tb/core 的 tohost 监视符号）*/
  tohost   = 0x80001000;
  fromhost = 0x80001008;

  /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
}
