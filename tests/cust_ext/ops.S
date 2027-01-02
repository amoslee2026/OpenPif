# ops.S — XTheadCondMov + XTheadMac mnemonic form (xPack GCC 15.2 cross-check).
#
# Assembled by tests/cust_ext/run.sh with the xPack toolchain when present:
#   riscv-none-elf-as -march=rv64gc_xtheadcondmov_xtheadmac
# The resulting words must equal the `.insn` encodings used by condmac.c and the
# mask/match table in rtl/decode/openpif_decode_pkg.sv (0xfe00_707f).
    .text
    th.mveqz  x7, x6, x3
    th.mvnez  x7, x6, x3
    th.mula   x5, x6, x11
    th.muls   x5, x6, x11
    th.mulaw  x5, x6, x11
    th.mulsw  x5, x6, x11
    th.mulah  x5, x6, x11
    th.mulsh  x5, x6, x11
