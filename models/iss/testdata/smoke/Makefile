# 工具链：riscv64-unknown-elf-* 从 PATH 解析；自建工具链可用
#   make smoke RISCV_PREFIX=<riscv/bin/>riscv64-unknown-elf-
# 指定（前缀以连字符结尾）。若该工具链依赖自带的兼容库（如 mpfr），
# 额外导出 LD_LIBRARY_PATH 指向该库目录即可。
RISCV_PREFIX ?=
LD_LIBRARY_PATH ?=

smoke:
	LD_LIBRARY_PATH="$(LD_LIBRARY_PATH)" \
	$(RISCV_PREFIX)riscv64-unknown-elf-gcc \
	  -march=rv64i -mabi=lp64 -nostdlib -T testdata/smoke/link.ld -Wl,--no-relax \
	  -o /tmp/openpifiss-smoke.elf testdata/smoke/tohost.S
	go run ./cmd/openpifiss --elf /tmp/openpifiss-smoke.elf --mem-base 0x80000000 --mem-size 0x100000 --tohost 0x80080000 --max-insn 1000
