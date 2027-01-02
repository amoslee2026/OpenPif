/* m3_core_cov 链接脚本：程序基址 0x8000_0000（复位向量）。
 * 代码/数据都放在 1GB 恒等大页 [0x8000_0000, 0xBFFF_FFFF) 内，
 * 便于 S/U 态开启分页后继续取指与访问 signature/tohost：
 *   0x80002000 signature（16×8B = 128B，end_signature 对齐 harness --sig-size）
 *   0x80001000 tohost
 *   0x8000_9000 根页表 / 0x8000_A000 一级 / 0x8000_B000 零级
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
