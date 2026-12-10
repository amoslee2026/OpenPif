/* link.ld — SoC PIC 冒烟程序的裸机链接脚本（入口 0x8000_0000） */
OUTPUT_ARCH(riscv)
ENTRY(_start)

SECTIONS
{
    . = 0x80000000;
    .text : { *(.text.init) *(.text*) }
    .rodata : { *(.rodata*) }
    .data : { *(.data*) }
    .bss : { *(.bss*) *(COMMON) }
    . = ALIGN(16);
    _stack_top = . + 0x4000;
}
