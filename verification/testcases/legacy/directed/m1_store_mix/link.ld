/* m1_store_mix 链接脚本：复位向量必须落在 0x8000_0000（harness 从该地址取指）。
 *
 * 布局（全部绝对寻址，程序里用 li/la，不依赖相对布局）：
 *   0x8000_0000  .text.start —— 12 字节的跳转桩（`j` 到真正的入口）
 *   0x80002000  signature（harness 固定 --sig-base，128 B）
 *   0x80001000  tohost
 *   0x8000_3000  主程序 .text（用例较大，避开上面两页）
 *   0x8000_5000  期望数据 .data
 *   0x8000_8000  40×64 B 探针缓冲区 + 0x3000 读回影子区（不在镜像里）
 * 镜像从 0x8000_0000 连续装载（中间的空洞由 hex 里的 0 填充），因此 .text.start
 * 必须是最先放置的段。
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text.start : { *(.text.start) }
  . = 0x80003000;
  .text : { *(.text*) }
  . = 0x80005000;
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;
}

/* HTIF / riscv-tests 约定符号（与 harness 的 --sig-base 一致） */
begin_signature = 0x80002000;
end_signature = 0x80002080;

tohost = 0x80001000;
fromhost = 0x80001008;
