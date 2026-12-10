/* m3_illegal_cov 链接脚本：程序基址 0x8000_0000（M1 复位向量）。
   signature/tohost 布局与 m3_decode_cov 一致（harness + ISS 共用 128 B 签名窗口）。 */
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
end_signature = 0x80002080;   /* 16×8B = 128B，与 build.sh 的 --sig-range 一致 */

tohost = 0x80001000;      /* 绝对符号：Spike HTIF 用 */
fromhost = 0x80001008;
