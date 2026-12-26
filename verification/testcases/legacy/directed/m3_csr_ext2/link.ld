/* m3_csr_ext2 链接脚本：程序基址 0x8000_0000（复位向量）。
 * 本用例只跑 M 态（bare，不建页表），代码/数据/签名/tohost 全在 1 MiB RAM 内：
 *   0x80002000 signature（16×8B = 128B，end_signature 对齐 harness --sig-size）
 *   0x80001000 tohost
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
end_signature = 0x80002080;

tohost = 0x80001000;
fromhost = 0x80001008;
