/* pmu_prof 链接脚本（基于 models/model_v2/cmd/coremark/port/link.ld）
 *
 * 与评分 S-ELF 保持**同一代码布局**（镜像 0x8000_0000 起、函数相对顺序不变），
 * 这样 i10 的取指/数据地址与 golden 只差 crt0/钩子的几十字节，拍数可比。
 *
 * 唯一的额外约定：PMU 快照落 `0x8000_1800`（sysmap 段 0 的 4 KB IO/uncached 页，
 * 见 rtl/mmu/openpif_sysmap.sv）。这个地址落在 CoreMark 的 core_matrix 函数体上，
 * 但快照只在 `portable_fini` 里（报告打印之后、tohost 之前）写一次——那时矩阵
 * 函数已经执行完不会再取指，覆盖是安全的；写 Device 页才能到 AXI，让 harness 的
 * `+dump` 从 RAM 读回（cacheable DRAM 的写停在 L1D，dump 看不到）。
 */
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
  RAM (rwx) : ORIGIN = 0x80000000, LENGTH = 64M
}

SECTIONS
{
  .text : {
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
  . += 0x10000;              /* 64 KiB stack */
  _stack_top = .;

  /* HTIF anchors（harness 拦截这些地址） */
  tohost   = 0x80001000;
  fromhost = 0x80001008;

  /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
}
