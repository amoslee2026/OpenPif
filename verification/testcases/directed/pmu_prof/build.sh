#!/usr/bin/env bash
# build.sh — pmu_prof：带 PMU 编程/抓取的 CoreMark i<N>（真核 Verilator 用 ELF）
#
# 与 models/model_v2/cmd/coremark/build_coremark.sh 的 S-ELF 口径**只差 crt0 与钩子**：
#   * 同一份 CoreMark 源（本目录 src/coremark，取自 eembc/coremark；与 golden
#     `coremark-hp10` 的源相同）
#   * 同一 CFLAGS：-march=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64d
#                   -O2 -funroll-all-loops -finline-functions
#                   -ffreestanding -fno-common -fno-builtin -ffunction-sections
#                   -fdata-sections -DITERATIONS=N -DPERFORMANCE_RUN=1
#                   -DTOTAL_DATA_SIZE=2000 -DHAS_FLOAT=0 ... -DMEM_METHOD=0
#   * 唯一增量：src/crt0_pmu.S（多一条 `jal ra, pmu_arm`）与 src/pmu_hooks.c
#     （pmu_arm 编程 mhpmevent + --wrap=start_time/stop_time/portable_fini 抓快照）。
#   因此 CoreMark 的目标码与 golden（`models/model_v2/cmd/coremark/testdata/coremark-hp10.elf`，
#   sha256 50f3828b…）**逐字节同源**，链接顺序也与 golden 一致（见下方 link_objs），
#   函数地址只差 4 B；i10 的 retired 与 golden 一致（2,992,295 vs 2,992,052），
#   拍数差 −0.70%（1,758,662 vs 1,771,111，来自 +4 B PC 偏移与数据段 +0x2c0）。
#   探针/PMU 对照全部在同一运行内完成，不受影响。
#
# 已验证：用 Xuantie V2.8.1 + 本目录 src/coremark 重编的 golden 与 50f3828b 完全一致。
#
# 工具链（默认用**玄铁 V2.8.1**：仓内 S-ELF（sha256 50f3828b…）就是它构建的，
# 这样 CoreMark 的目标码与 golden 逐字节同源，拍数/探针才与 1,771,111 基线可比）：
#   TC=${RISCV_TC:-$HOME/thead/refs_tools/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V2.8.1}
#   也可用 RISCV_TC 指向任意 rv64 gc+zba/zbb/zbc/zbs/zicond 的 RISC-V GCC
#   （xpack 15.2 亦可，但代码生成不同 ⇒ retired/拍数不可与 golden 对照，只用于排障）。
#
# 用法：
#   bash verification/testcases/directed/pmu_prof/build.sh                 # ITERATIONS=10
#   ITERATIONS=1 bash verification/testcases/directed/pmu_prof/build.sh
#   bash verification/testcases/directed/pmu_prof/build.sh --dump          # 额外产 objdump
#
# 产物（不入库）：
#   verification/testcases/directed/pmu_prof/build/pmu_coremark_i<N>.elf
#   verification/testcases/directed/pmu_prof/build/pmu_coremark_i<N>.map / .dump（--dump）
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
iters="${ITERATIONS:-10}"
out="$here/build"
elf="$out/pmu_coremark_i${iters}.elf"

tc="${RISCV_TC:-${HOME}/thead/refs_tools/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V2.8.1}"
if [[ -x "$tc/bin/riscv64-unknown-elf-gcc" ]]; then
    prefix="$tc/bin/riscv64-unknown-elf-"
elif [[ -x "$tc/bin/riscv-none-elf-gcc" ]]; then
    prefix="$tc/bin/riscv-none-elf-"
elif command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then
    prefix="$(command -v riscv64-unknown-elf-gcc | sed 's/gcc$//')"
elif command -v riscv-none-elf-gcc >/dev/null 2>&1; then
    prefix="$(command -v riscv-none-elf-gcc | sed 's/gcc$//')"
else
    echo "error: 找不到 RISC-V GCC（设 RISCV_TC 指向 xpack/XuanTie 安装根）" >&2
    exit 1
fi
# 工具链的共享依赖（libmpfr/libmpc/libgmp 等）随包放在 lib/ 与 libexec/
[[ -d "$tc/libexec" ]] && export LD_LIBRARY_PATH="$tc/libexec:$tc/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

march="rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei"
abi="lp64d"
opt="-O2 -funroll-all-loops -finline-functions"
src="$here/src"
cmsrc="$src/coremark"

mkdir -p "$out/obj"
objs=()
# CoreMark 算法/框架源码：与 golden 相同的 6 个 TU
for f in core_list_join core_main core_matrix core_state core_util; do
    "${prefix}gcc" -march="$march" -mabi="$abi" -mcmodel=medany $opt \
        -ffreestanding -fno-common -fno-builtin -nostdlib -nostartfiles \
        -ffunction-sections -fdata-sections \
        -DITERATIONS="$iters" -DPERFORMANCE_RUN=1 -DTOTAL_DATA_SIZE=2000 \
        -DHAS_FLOAT=0 -DHAS_TIME_H=0 -DUSE_CLOCK=0 -DHAS_STDIO=0 -DHAS_PRINTF=0 \
        -DMAIN_HAS_NOARGC=1 -DMAIN_HAS_NORETURN=0 -DMEM_METHOD=0 -DSEED_METHOD=2 \
        -I"$src" -I"$cmsrc" \
        -c "$cmsrc/$f.c" -o "$out/obj/$f.o"
    objs+=("$out/obj/$f.o")
done
# 端口（计时/串口/tohost）——与 models/model_v2/cmd/coremark/port/core_portme.c 同源
"${prefix}gcc" -march="$march" -mabi="$abi" -mcmodel=medany $opt \
    -ffreestanding -fno-common -fno-builtin -nostdlib -nostartfiles \
    -ffunction-sections -fdata-sections \
    -DITERATIONS="$iters" -DPERFORMANCE_RUN=1 -DTOTAL_DATA_SIZE=2000 \
    -DHAS_FLOAT=0 -DHAS_TIME_H=0 -DUSE_CLOCK=0 -DHAS_STDIO=0 -DHAS_PRINTF=0 \
    -DMAIN_HAS_NOARGC=1 -DMAIN_HAS_NORETURN=0 -DMEM_METHOD=0 -DSEED_METHOD=2 \
    -I"$src" -I"$cmsrc" \
    -c "$src/core_portme.c" -o "$out/obj/core_portme.o"
objs+=("$out/obj/core_portme.o")
# PMU 钩子 + 启动
"${prefix}gcc" -march="$march" -mabi="$abi" -mcmodel=medany $opt \
    -ffreestanding -fno-common -fno-builtin -nostdlib -nostartfiles \
    -ffunction-sections -fdata-sections -I"$src" -I"$cmsrc" \
    -c "$src/pmu_hooks.c" -o "$out/obj/pmu_hooks.o"
objs+=("$out/obj/pmu_hooks.o")
"${prefix}gcc" -march="$march" -mabi="$abi" -mcmodel=medany \
    -c "$src/crt0_pmu.S" -o "$out/obj/crt0_pmu.o"
objs+=("$out/obj/crt0_pmu.o")

# 链接顺序 MUST 与 golden 一致：build_coremark.sh 用 "$OBJ"/*.o（glob = 字母序
# core_list_join, core_main, core_matrix, core_portme, core_state, core_util,
# crt0）。顺序不同会让 -ffunction-sections 的 .text.* 重新排序（例如
# core_bench_state 从 0x2ee2 挪到 0x268e），i10 实测差 ~3.4%——那不是 PMU 的
# 收益，是布局假象。这里把 pmu_hooks 排在最后，CoreMark 函数地址与 golden
# 只差 _start 多出的 4 B。
link_objs=("$out/obj/core_list_join.o" "$out/obj/core_main.o" "$out/obj/core_matrix.o"
           "$out/obj/core_portme.o" "$out/obj/core_state.o" "$out/obj/core_util.o"
           "$out/obj/pmu_hooks.o" "$out/obj/crt0_pmu.o")

"${prefix}gcc" -march="$march" -mabi="$abi" -mcmodel=medany \
    -nostdlib -nostartfiles -T "$here/link.ld" \
    -Wl,--gc-sections -Wl,--undefined=g_iterations \
    -Wl,--wrap=start_time -Wl,--wrap=stop_time -Wl,--wrap=portable_fini \
    -Wl,-Map="$out/pmu_coremark_i${iters}.map" \
    -o "$elf" "${link_objs[@]}" -lgcc

if [[ "${1:-}" == "--dump" ]]; then
    "${prefix}objdump" -d "$elf" > "$out/pmu_coremark_i${iters}.dump"
fi

echo "[pmu_prof] elf  -> $elf"
echo "[pmu_prof] sha256=$(sha256sum "$elf" | cut -d' ' -f1)"
echo "[pmu_prof] iters=$iters march=$march abi=$abi"
"${prefix}size" "$elf" 2>/dev/null || true
