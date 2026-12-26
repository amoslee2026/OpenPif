/* link.ld —— m6_* 定向用例通用链接脚本（与 m3_fault/link.ld 同构）
 * 约定（utils/regress_legacy.sh 与本仓 core harness 一致）：
 *   0x8000_0000  程序/数据（复位向量；代码 < 4 KiB 便于放恒等大页）
 *   0x8000_1000  tohost（sysmap 段 0 = Device/NC，写 1 = PASS）
 *   0x8000_2000  signature（cacheable DRAM，16 × 64 bit = 128 B）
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
}

begin_signature = 0x80002000;
end_signature   = 0x80002080;

tohost   = 0x80001000;
fromhost = 0x80001008;
