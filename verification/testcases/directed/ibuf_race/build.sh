#!/usr/bin/env bash
# build.sh — 编译 ibuf_race 的相位变体（IDLE_N × ECALL_K）
#
# 每个变体都是**独立 binary**（IDLE_N / ECALL_K / ITERS 都是编译期常量），
# 一个 binary 对应矩阵里的一格；同一格重复跑 = 同 binary 重复（只变仿真相位）。
#
# 用法:
#   bash build.sh                        # 默认 idle 0..7 × k 1..4 = 32 个变体
#   bash build.sh --idle 0,3,7 --k 1,4   # 只编指定组合
#   ITERS=128 bash build.sh
#
# 产物（不入库）: build/ibuf_race_n<IDLE>_k<K>.elf / .dump / .map
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
out="$here/build"
src="$here/ibuf_race.S"
iters="${ITERS:-64}"

tc="${RISCV_TC:-${HOME}/thead/refs_tools/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V2.8.1}"
if [[ ! -x "$tc/bin/riscv64-unknown-elf-gcc" ]]; then
    tc="$(sed -n 's/^: "${QY_TOOLCHAIN:=\(.*\)}"$/\1/p' "$root/utils/paths.sh" 2>/dev/null || true)"
fi
[[ -x "$tc/bin/riscv64-unknown-elf-gcc" ]] || {
    echo "[ibuf_race] 找不到 RISC-V 工具链（RISCV_TC / QY_TOOLCHAIN）" >&2; exit 3; }
# 玄铁包把 libmpfr/libmpc/libgmp 放在 lib/、libexec/（与 pmu_prof/build.sh 同口径）
[[ -d "$tc/libexec" ]] && export LD_LIBRARY_PATH="$tc/libexec:$tc/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

march="rv64gc_zicsr_zifencei"
abi="lp64d"
IDLES=(0 1 2 3 4 5 6 7)
KS=(1 2 3 4)
FENCE_I=0
SMC=0
SMC_FAR=0
LINE_CHK=0
TB_OFF=0
MC_OK=11
TIMER_P=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --idle) IFS=',' read -r -a IDLES <<< "$2"; shift 2 ;;
        --k)    IFS=',' read -r -a KS    <<< "$2"; shift 2 ;;
        --fencei) FENCE_I=1; shift ;;
        --smc)    SMC=1; shift ;;
        --smc-far) SMC=1; SMC_FAR=1; shift ;;
        --line-check) LINE_CHK=1; shift ;;
        --tb-official) TB_OFF=1; shift ;;
        --selftest-fail) MC_OK=12; shift ;;
        --timer=*) TIMER_P=${1#--timer=}; shift ;;
        --dump) DUMP=1; shift ;;
        *) echo "unknown arg $1" >&2; exit 2 ;;
    esac
done
sfx=""
[[ "$FENCE_I" == 1 ]] && sfx="${sfx}f"
[[ "$SMC" == 1 ]] && sfx="${sfx}s"
[[ "$SMC_FAR" == 1 ]] && sfx="${sfx}S"
[[ "$LINE_CHK" == 1 ]] && sfx="${sfx}L"
[[ "$TB_OFF" == 1 ]] && sfx="${sfx}o"
[[ "$MC_OK" == 12 ]] && sfx="${sfx}x"
[[ "$TIMER_P" != 0 ]] && sfx="${sfx}t${TIMER_P}"

mkdir -p "$out"
for n in "${IDLES[@]}"; do
    for k in "${KS[@]}"; do
        name="ibuf_race_n${n}_k${k}${sfx}"
        elf="$out/$name.elf"
        "${tc}/bin/riscv64-unknown-elf-gcc" \
            -march="$march" -mabi="$abi" -mcmodel=medany -O2 \
            -nostdlib -nostartfiles -ffreestanding \
            -DIDLE_N="$n" -DECALL_K="$k" -DITERS="$iters" \
            -DFENCE_I="$FENCE_I" -DSMC="$SMC" -DSMC_FAR="$SMC_FAR" -DLINE_CHECK="$LINE_CHK" -DTB_OFFICIAL="$TB_OFF" \
            -DMCAUSE_OK="$MC_OK" -DTIMER_P="$TIMER_P" \
            -T "$here/link.ld" -Wl,-Map="$out/$name.map" \
            -o "$elf" "$src"
        [[ "${DUMP:-0}" == 1 ]] && \
            "${tc}/bin/riscv64-unknown-elf-objdump" -d "$elf" > "$out/$name.dump"
        printf '[ibuf_race] %-28s sha256=%s\n' \
            "$name.elf" "$(sha256sum "$elf" | cut -d' ' -f1 | cut -c1-16)"
    done
done
echo "[ibuf_race] iters=$iters march=$march -> $out"
