/* microbench 链接脚本（从 verification/testcases/directed/pmu_prof/link.ld 精简而来）
 *
 * 三个地址必须固定：
 *   0x8000_0000  .text.entry 入口存根 `_boot: j _start`（保证 ELF 首个 PT_LOAD
 *                落在镜像基址，harness 的 +dump 扫描起点正确）
 *   0x8000_1000  tohost（Device/NC 页：写必到 AXI，TB 才能看到退出）
 *   0x8000_1800  PMU 快照（同一个 Device/NC 页：cacheable 写会停在 L1D，dump 看不到）
 *   0x8000_2000  代码（cacheable DRAM）
 *   0x8001_0000  基准数据（cacheable DRAM，64 B 对齐 = 一行 L1D）
 */
OUTPUT_ARCH("riscv")
ENTRY(_boot)

MEMORY
{
  RAM (rwx) : ORIGIN = 0x80000000, LENGTH = 64M
}

SECTIONS
{
  .text.entry 0x80000000 : { KEEP(*(.text.entry)) } > RAM

  .text 0x80002000 : {
    *(.text.init)
    *(.text .text.*)
    *(.rodata .rodata.*)
  } > RAM

  .data 0x80010000 : {
    . = ALIGN(64);
    *(.data .data.*)
  } > RAM

  . = ALIGN(16);
  __bss_start = .;
  .bss : { *(.bss .bss.*) *(COMMON) } > RAM
  __bss_end = .;

  . = ALIGN(16);
  . += 0x4000;              /* 16 KiB 栈（本组 kernel 不用栈，留作保险） */
  _stack_top = .;

  tohost   = 0x80001000;
  fromhost = 0x80001008;

  /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) *(.riscv.attributes) }
}
