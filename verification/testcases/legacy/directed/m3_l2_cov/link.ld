/* m3_l2_cov 链接脚本：程序基址 0x8000_0000（复位向量）。
 * signature 0x80002000（16×64 bit = 128 B）、tohost 0x80001000 由程序绝对
 * 寻址；用例的数据区全部用绝对地址（0x8004_0000 以上），因此只需保证
 * .text + .data 不越过 0x80002000。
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

/* HTIF 符号：Spike 需要 tohost/fromhost 才能退出并导出 signature */
begin_signature = 0x80002000;
end_signature = 0x80002080;   /* 16×8B = 128B，与 build.sh 的 --sig-range 一致 */

tohost = 0x80001000;      /* 绝对符号：Spike HTIF 用 */
fromhost = 0x80001008;
