# tohost_nc.s - directed regression: NC/MMIO (Device) store/load must reach AXI (I-45)
#
# Expected (M-mode bare, sysmap reset defaults):
#   0x1000_0000  UART    -> Device/NC: NC_ST on AXI (TB captures uart=O)
#   0x1000_0004          -> Device/NC: NC_LD returned via AXI
#   0x8000_2000  DRAM    -> cacheable: L1D only, no AXI AW
#   0x8000_1000  tohost  -> Device/NC: NC_ST on AXI, TB tohost monitor reports 2
#
# Build / run (real-core wrapper):
#   riscv64-unknown-elf-gcc -march=rv64imac -mabi=lp64 -nostdlib -nostartfiles \
#       -T verification/testcases/directed/tohost_nc.ld -o /tmp/tohost_nc.elf \
#       verification/testcases/directed/tohost_nc.s
#   bash utils/run_core_rtl.sh --elf /tmp/tohost_nc.elf \
#       --dut-src verification/tb/core/openpif_core_dut_rtl.sv --max-cycles 20000 \
#       --tohost-expect 2 --rtl-extra "$(printf '%s ' rtl/**/*.sv)"
#   Expect: status=pass retired=30 cycles=144 tohost=0x2 reason=tohost uart=O
    .section .text.init
    .globl _start
_start:
    li   t4, 0x10000000
    li   t5, 0x4F           /* 'O' */
    sb   t5, 0(t4)          /* UART 0x1000_0000 -> NC_ST */
    li   t4, 0x10000004
    lbu  a1, 0(t4)          /* Device load -> NC_LD (data path check) */
    li   t2, 0x80002000
    li   t3, 0x11223344
    sd   t3, 0(t2)          /* normal DRAM store -> cached (no AW) */
    ld   a2, 0(t2)          /* read back (fwd/L1D) */
    li   t0, 0x80001000
    li   t1, 2
    sd   t1, 0(t0)          /* tohost = 2 -> NC_ST, fires tohost */
1:  j    1b
