/* m3_mmu_cov 链接脚本：
 *   .text  0x8000_0000 起（代码/签名/tohost 观测区都在 .text 前 12 KB 内）
 *   .mml   固定在 0x8000_3000 —— 这是 PMP 用例里「锁定 X-only」页的物理地址，
 *          MML/MMWP 段必须从该页取指（MUST 与 m3_mmu_cov.S 的 MML_CODE 一致）。
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text*) }
  . = 0x80003000;
  .mml  : { *(.mml) }
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;
}

begin_signature = 0x80002000;
end_signature = 0x80002080;

tohost = 0x80001000;
fromhost = 0x80001008;
