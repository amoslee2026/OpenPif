/* Copyright (c) 2026
 * SPDX-License-Identifier: Apache-2.0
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
