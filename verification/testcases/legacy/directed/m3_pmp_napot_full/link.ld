/* m3_pmp_napot_full 链接脚本：
 *   .text     0x8000_0000 起（M/S 代码；MUST < 0xE00，见 ASSERT——
 *             0x8000_0E00 是「4 KiB 窗口内」的数据槽，0x80002000 起是 signature）
 *   .text.far 0x800F_F000（「远端代码页」：S 态在 4 KiB 之外取指执行 ecall 桩，
 *             证明全 1 NAPOT 放行的不是只有代码所在那一页）
 *
 * 两个段分别落在 RAM（1 MiB @ 0x8000_0000）内，hex 用 `@地址` 分块装载。
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text) }

  .text.far 0x800FF000 : { *(.text.far) }

  /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.note*) }

  ASSERT(SIZEOF(.text) <= 0xE00, "m3_pmp_napot_full: .text 超过 0xE00（会撞上窗口数据槽/signature）")
}

begin_signature = 0x80002000;
end_signature   = 0x80002080;   /* 32 × 32 bit = 128 B */

tohost   = 0x80001000;
fromhost = 0x80001008;
