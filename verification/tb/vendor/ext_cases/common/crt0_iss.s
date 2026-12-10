# crt0_iss.s — ext_cases 的 ISS 专用最小启动（只为与 RTL 用例共用同一份 main）
#
# 为什么需要它：官方 TB 的 crt0_hp.s 会写 4 个厂商 CSR 并装 mtvec/向量表，
# openpifiss 的功能模型没有这些必然副作用（且 print 窗口 0x01ff_fff0 不在它的
# RAM 映射内），直接跑会陷入/越界。这里给出**等价可观测协议**的最小启动：
#   · 置 MXSTATUS.CUSTISAEE=1（与 crt0_hp 同一门控初值）；
#   · sp = 链接脚本的 __kernel_stack；
#   · __exit / __fail：写 tohost=0x8000_f000（1=PASS，0xdead=FAIL）后 ebreak。
# 用例源文件通过 `-Wa,--defsym,ISS_BUILD=1` 把 PRINTCH 编译成空操作。
#
# 链接：仍用 verification/tb/vendor/linker_hp.lcf（crt0.o 必须叫这个名字并排第一）。
# 运行：go -C models/iss run ./cmd/openpifiss --elf <case>.elf --tohost 0x8000f000

  .text
  .global __start
__start:
  li      t0, 0x400000            # MXSTATUS.CUSTISAEE (bit22)
  csrs    mxstatus, t0
  la      sp, __kernel_stack
  jal     main

  .global __exit
__exit:
  li      t0, 0x8000f000          # tohost
  li      t1, 1
  sd      t1, 0(t0)
  ebreak

  .global __fail
__fail:
  li      t0, 0x8000f000
  li      t1, 0xdead
  sd      t1, 0(t0)
  ebreak
