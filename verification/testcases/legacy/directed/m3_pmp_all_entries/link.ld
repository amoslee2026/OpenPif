/* m3_pmp_all_entries 链接脚本
 *
 *   .text  0x8000_0000 起（M 态全部代码 + S 态检查代码，同一页）
 *          MUST < 0xE00：0x80002000 起是 signature，0x80001000 是 tohost；
 *          0x8000_0E00 之后留一页余量，link.ld 用 ASSERT 把越界挡在编译期。
 *
 * 本用例**不需要** .text.far：entry14 只授予 0x8000_0000 这一页（4 KiB NAPOT），
 * S 态代码就在这一页内；entry15 授予的 0x800F_F000 只做数据访问（load 放行、
 * store 被拒），不从中取指。
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text) }

  /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.note*) }

  ASSERT(SIZEOF(.text) <= 0xE00, "m3_pmp_all_entries: .text 超过 0xE00（会撞上 signature）")
}

begin_signature = 0x80002000;
end_signature   = 0x80002080;   /* 32 × 32 bit = 128 B */

tohost   = 0x80001000;
fromhost = 0x80001008;
