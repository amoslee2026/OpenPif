/* m2_trap_su 链接脚本：程序基址 0x8000_0000（M2 复位向量）。
 * 陷阱入口放在固定地址，供 mtvec/stvec 的 vectored 模式使用：
 *   0x8000_2800 mtvec.BASE（M 同步异常）
 *   0x8000_1804 mtvec.BASE + 4×1（M SSI 中断，vectored）
 *   0x8000_2900 stvec.BASE（S 同步异常）
 *   0x8000_1904 stvec.BASE + 4×1（S SSI 中断，vectored）
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text*) }
  . = 0x80002800;
  .handlers : { *(.handlers) }
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;
}

/* HTIF 符号：Spike 需要 tohost/fromhost 才能退出并导出 signature */
begin_signature = 0x80002000;
end_signature = 0x80002080;   /* 16×8B = 128B，与 harness/build.sh 的 --sig-range 一致 */

tohost = 0x80001000;      /* 绝对符号：Spike HTIF 用 */
fromhost = 0x80001008;
