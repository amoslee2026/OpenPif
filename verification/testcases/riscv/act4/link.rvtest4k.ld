/* Copyright (c) 2026
 * SPDX-License-Identifier: Apache-2.0
 *
 * link.rvtest4k.ld — ACT4 镜像布局变体（OPENPIF RTL 用）
 *
 * 与 config/act/cores/openpif/openpif/link.ld（tracked 原件，未改动）的唯一差别：
 * 在 `.text.init` 之后显式空出 0x8000_1000..0x8000_1fff 这 4 KB，只留给 tohost；
 * `.text.rvtest`（测试代码本体）从 0x8000_2000 起。
 *
 * 原因：OPENPIF 的 sysmap 段 0 把 0x8000_1000 这 4 KB 硬定为 IO/uncached（tohost 页，
 * rtl/mmu/openpif_sysmap.sv）。ACT 默认把测试代码紧接 .text.init 放在 0x8000_1000，
 * 于是代码本体落进 IO 页：取指走 NC、自改码（fence.i 用例写 0x8000_1080）与签名区
 * 读写都绕过 cache，实测 Zifencei-fence.i-00 报 x17=4 / 期望 8（tohost=3）。
 * 留出这 4 KB 后同一用例 tohost=1 PASS（logs/act/rtl/diag4_zifencei）。
 *
 * 用法：本文件是 tracked link.ld 的 drop-in 替换，见同目录 README.md 的生成流程。
 *
 * Linker script for the OPENPIF functional model (models/model_v2/cmd/iss).
 *
 * The model maps RAM at 0x8000_0000 (1 GiB window, demand-allocated) and
 * treats a write to the `tohost` symbol as the end of the run.  The UART byte
 * port is at 0x1000_0000.
 *
 * If RAM_ORIGIN/RAM_LENGTH change here, change memory.regions in sail.json to
 * match.
 */
RAM_ORIGIN = 0x80000000;
RAM_LENGTH = 0x08000000; /* 128 MiB */
TEST_BASE = RAM_ORIGIN;
NUM_HARTS = 1;

STACK_SIZE = 0x20000;

OUTPUT_ARCH( "riscv" )
ENTRY(rvtest_entry_point)

MEMORY
{
  ram (rwx) : ORIGIN = RAM_ORIGIN, LENGTH = RAM_LENGTH
}

PROVIDE(__stack_size = STACK_SIZE);
PROVIDE(__num_harts = NUM_HARTS);

SECTIONS
{
  ASSERT(TEST_BASE >= ORIGIN(ram) && TEST_BASE < ORIGIN(ram) + LENGTH(ram), "TEST_BASE is outside RAM")

  .text.init   TEST_BASE : { *(.text.init) } > ram
  /* ActRerun 2026-11-26：OPENPIF sysmap 段 0 把 0x8000_1000 这 4 KB 定为 IO/uncached
     （tohost 页）。ACT 默认把 .text.rvtest 紧接着 .text.init 放在 0x8000_1000，
     测试代码本体就落在 IO 页里（自改码 fence.i、签名区写读全走 NC 路径）。
     这里显式空出 0x8000_1000..0x8000_1fff 给 tohost，测试代码从 0x8000_2000 起。 */
  . = TEST_BASE + 0x2000;
  .text.rvtest . : { *(.text.rvtest) *(.text.rvtest.*) } > ram

  . = ALIGN(0x4000);
  .rodata . : { *(.rodata) *(.rodata.*) *(.srodata) *(.srodata.*) } > ram
  .data   . : { *(.data) *(.data.*) *(.sdata) *(.sdata.*) } > ram

  . = ALIGN(16);
  .bss . : {
    __bss_start = .;
    *(.sbss) *(.sbss.*) *(.bss) *(.bss.*) *(COMMON)
    . = ALIGN(16);
    __bss_end = .;
  } > ram

  . = ALIGN(16);
  __stack_bottom = .;
  . += __stack_size * __num_harts;
  __stack_top = .;

  . = ALIGN(0x1000);
  .text.rvmodel . : { *(.text.rvmodel) *(.text.rvmodel.*) *(.text) *(.text.*) } > ram

  /* The halt word: any write ends the simulation in models/model_v2/cmd/iss. */
  . = ALIGN(0x1000);
  .tohost . : { *(.tohost) } > ram

  . = ALIGN(0x1000);
  _end = .;

  ASSERT(_end <= ORIGIN(ram) + LENGTH(ram), "ACT ELF exceeds RAM")
}
