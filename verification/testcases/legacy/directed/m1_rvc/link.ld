/* m1_rvc 链接脚本：程序基址 0x8000_0000（复位向量）；签名区/tohost 与 harness 常量一致。 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text*) }
  /* trap 入口单独成段并 4 字节对齐：IALIGN=16 时 mtvec[1] 有语义（2 字节对齐
     的向量地址是合法的），而本仓 ISS 与部分工具链按 4 字节对齐口径取向量。
     用例显式对齐，两侧口径一致（见 m1_rvc/README.md「已知差异」）。 */
  . = ALIGN(4);
  .trap : { *(.trap) }
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;
}

/* HTIF 符号：Spike 需要 tohost/fromhost 才能退出并导出 signature（^0x80001000 与 harness 一致） */
/* riscv-tests 约定符号：Spike 的 +signature= 据此确定 dump 区间 */
begin_signature = 0x80002000;
end_signature = 0x80002080;   /* 16×8B = 128B，与 build.sh 的 --sig-range 一致 */

tohost = 0x80001000;      /* 绝对符号：Spike HTIF 用 */
fromhost = 0x80001008;
