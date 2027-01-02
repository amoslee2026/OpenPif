/* m3_intr_redirect 链接脚本：程序基址 0x8000_0000。
   陷阱入口放固定地址：
     0x8000_2800 mtvec.BASE（M 同步异常）+ 中断矢量（MODE=1）
     0x8000_2A00 stvec（MODE=0，直接入口）
   signature 0x80002000（NC 窗口，harness 导出），tohost 0x80001000。
   .data 放 0x8000_4000（cacheable 窗口）存期望表。 */
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : { *(.text*) }

  . = 0x80002800;
  .handlers : { *(.handlers) }

  . = 0x80004000;
  .data : { *(.data*) *(.sdata*) }
  .bss  : { *(.bss*) *(COMMON) }
  _end = .;

  begin_signature = 0x80002000;
  end_signature   = 0x80002080;

  tohost   = 0x80001000;
  fromhost = 0x80001008;
}
