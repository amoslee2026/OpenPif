/* m2_amo 链接脚本：程序基址 0x8000_0000（复位向量），纯 .text 镜像
 *（本用例不用 .data：AMO 数据区 0x8000_3000 在运行期初始化，避免镜像
 *  越过 0x80002000 的 signature 窗口）。
 *   0x80002000 signature（16×8B）
 *   0x80001000 tohost
 *   0x8000_3000 AMO 数据区（运行期初始化）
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
