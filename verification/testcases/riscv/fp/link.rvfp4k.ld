/* link.rvfp4k.ld — official riscv-tests platform link layout for OPENPIF RTL
 *
 * 与上游 riscv-tests/env/p/link.ld 的差别：
 *   1) `.tohost` 固定在 0x8000_1000 —— OPENPIF sysmap 段 0 的 4 KB IO/uncached 页
 *      （rtl/mmu/openpif_sysmap.sv），也是 TB `+tohost=0x80001000` 的监视地址；
 *   2) `.text.init` 从 0x8000_2000 起，避开 tohost 页。
 *
 * 原因：上游 link.ld 把 `.tohost` 放在 `.text.init` 之后的 ALIGN(0x1000)。小测试
 * 的 .text.init < 4 KB，tohost 恰好落在 0x8000_1000；但 rv64ud/move 的 .text.init
 * 为 0x10bc，tohost 被推到 0x8000_2000（cacheable DRAM），且代码跨入 0x8000_1000
 * 的 IO 页。结果 TB 监视 0x8000_1000 永远看不到 tohost 写（DRAM 写也停在 L1D），
 * 测试跑到 max_cycles 判 fail。
 *
 * 用法：run_rtl.sh 在 rsync 出工作副本后，用本文件覆盖工作副本的 env/p/link.ld
 * （只改 logs/act/work/riscv-fp 下的副本，不改外部 riscv-tests checkout）。
 * 本脚本不移动代码中的 tohost 引用；所有 `la tohost` 由链接器直接解析到 0x8000_1000。
 */
OUTPUT_ARCH( "riscv" )
ENTRY( _start )

SECTIONS
{
  /* tohost page first (0x8000_1000..0x8000_1fff reserved by OPENPIF sysmap) */
  . = 0x80001000;
  .tohost : { *(.tohost) }

  . = 0x80002000;
  .text.init : { *(.text.init) }
  . = ALIGN(0x1000);
  .text : { *(.text) *(.text.*) }
  . = ALIGN(0x1000);
  .rodata : { *(.rodata) *(.rodata.*) *(.srodata) *(.srodata.*) }
  . = ALIGN(0x1000);
  .data : { *(.data) *(.data.*) *(.sdata) *(.sdata.*) }
  . = ALIGN(0x1000);
  .bss : { *(.bss) *(.bss.*) *(.sbss) *(.sbss.*) *(COMMON) }
  . = ALIGN(0x1000);
  _end = .;

  ASSERT(. <= 0x88000000, "riscv-tests FP ELF exceeds 128 MiB DRAM")
}
