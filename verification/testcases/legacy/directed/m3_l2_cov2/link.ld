/* m3_l2_cov2 链接脚本：程序基址 0x8000_0000（复位向量）。
 * signature 0x80002000（16×64 bit = 128 B）、tohost 0x80001000 由程序绝对
 * 寻址；main .text 只占 0x8000_0000..0x8000_0FFF。
 *
 * S3 段的 15 个「取指填行」桩（frag0..frag14）必须落在**同一个 L2 set/bank**
 * 里、且彼此 tag 不同（L2 tag = PA[39:14]）：基址 0x8001_1040 = set 0x20 /
 * bank1（PA[6]=1），间距 0x8000（只动 PA[15] 以上）→ 15 条互不相同的 tag、
 * 同一个 (set=0x20, bank=1)。全部地址 < 0x8010_0000（1 MiB RAM）：
 * frag14 @ 0x8008_1040。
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

  . = 0x80011040;  .frag0  : { *(.frag0)  }
  . = 0x80019040;  .frag1  : { *(.frag1)  }
  . = 0x80021040;  .frag2  : { *(.frag2)  }
  . = 0x80029040;  .frag3  : { *(.frag3)  }
  . = 0x80031040;  .frag4  : { *(.frag4)  }
  . = 0x80039040;  .frag5  : { *(.frag5)  }
  . = 0x80041040;  .frag6  : { *(.frag6)  }
  . = 0x80049040;  .frag7  : { *(.frag7)  }
  . = 0x80051040;  .frag8  : { *(.frag8)  }
  . = 0x80059040;  .frag9  : { *(.frag9)  }
  . = 0x80061040;  .frag10 : { *(.frag10) }
  . = 0x80069040;  .frag11 : { *(.frag11) }
  . = 0x80071040;  .frag12 : { *(.frag12) }
  . = 0x80079040;  .frag13 : { *(.frag13) }
  . = 0x80081040;  .frag14 : { *(.frag14) }
}

/* HTIF 符号：Spike 需要 tohost/fromhost 才能退出并导出 signature */
begin_signature = 0x80002000;
end_signature = 0x80002080;   /* 16×8B = 128B，与 build.sh 的 --sig-range 一致 */

tohost = 0x80001000;      /* 绝对符号：Spike HTIF 用 */
fromhost = 0x80001008;
