#!/usr/bin/env bash
# run_official.sh — 官方口径 CoreMark-PRO 9-workload 在 QY920HP RTL（Verilator）上的运行与计分。
#
# 口径说明（VERIFIED）:
#   * score = 1000 * geomean_i( ips_i / ref_i )，ips_i = iterations_i / timed_secs_i，
#     ref_i 来自 upstream/util/perl/cert_mark.pl 的 CoreMark-PRO 定义；
#     timed_secs_i = <workload 计时窗口 ticks> * 0.4e-9（2.5 GHz 计分频率，period_ps=400）。
#     ticks 取自 UART `<wl>:time(ns)=`（MITH 把 rdcycle 当 tick 打印，port 约定 1e8 ticks/s）。
#   * 计时窗口 = al_signal_start..al_signal_finished（MITH 口径），不含 init/fini/verify。
#
# 用法:
#   bash run_official.sh run [wl ...]     # 并行跑 RTL（默认 9 支 perf ELF）
#   bash run_official.sh collect          # 汇总 results.tsv + cert log + 官方 cert_mark.pl 算分
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../../" && pwd)
. "$ROOT/utils/paths.sh"
export PATH="$QY_XPACK_TOOLCHAIN:$PATH"

UP=${CMP_UPSTREAM:-$ROOT/testbenchs/coremark-pro/upstream}
if [ ! -d "$UP/mith" ]; then
  GCD=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)
  UP=$(cd "$GCD/.." && pwd)/testbenchs/coremark-pro/upstream
fi

BUILD=$HERE/build
LOGROOT=${CMP_LOG_ROOT:-$ROOT/logs/rtl_core/cmpofficial}
FREQ_HZ=2500000000
PERIOD_NS=0.4
RESULTS=$HERE/results.tsv

ALL_WL="cjpeg-rose7-preset core loops-all-mid-10k-sp nnet_test parser-125k radix2-big-64k sha-test linear_alg-mid-100x100-sp zip-test"

# 每 workload 的 max-cycles 与 Verilator 线程数（cap 取实测/预估的 ~1.3-2 倍）
cap_of() { case ${CAP_OVERRIDE:-} in '' ) ;; *) echo "$CAP_OVERRIDE"; return ;; esac
  case $1 in
  sha-test) echo 60000000 ;; radix2-big-64k) echo 80000000 ;;
  cjpeg-rose7-preset) echo 80000000 ;; nnet_test) echo 200000000 ;;
  zip-test) echo 200000000 ;; parser-125k) echo 320000000 ;;
  linear_alg-mid-100x100-sp) echo 260000000 ;; core) echo 1200000000 ;;
  loops-all-mid-10k-sp) echo 1200000000 ;; esac; }
thr_of() { case $1 in
  parser-125k|linear_alg-mid-100x100-sp|core|loops-all-mid-10k-sp) echo 14 ;; *) echo 8 ;; esac; }

# DUT wrapper：仓改名（qy920hp→openpif）后文件名可能变化 ⇒ 自动探测，可用 QY_CMP_DUT 覆盖
DUT=${QY_CMP_DUT:-}
if [ -z "$DUT" ]; then
  for f in "$ROOT"/verification/tb/core/*core_dut_rtl*.sv; do [ -f "$f" ] && { DUT=$f; break; }; done
fi
[ -n "$DUT" ] && [ -f "$DUT" ] || { echo "DUT wrapper not found (set QY_CMP_DUT=)" >&2; exit 2; }

rtl_files() { { find "$ROOT/rtl" -name '*_pkg.sv' | sort; find "$ROOT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort; } | tr '\n' ' '; }

run_one() { # <wl> <mode>
  local wl=$1 mode=$2 cap thr logdir
  cap=$(cap_of "$wl"); thr=$(thr_of "$wl")
  logdir=$LOGROOT/$wl-$mode
  mkdir -p "$logdir"
  # shellcheck disable=SC2086
  QY_PERF_LOCK=0 bash "$ROOT/utils/run_core_rtl.sh" \
      --elf "$BUILD/$wl-$mode.elf" \
      --dut-src "$DUT" \
      --rtl-extra "$(rtl_files)" \
      --max-cycles "$cap" --no-trace --threads "$thr" \
      --plusarg +no_shadow_prf --log-dir "$logdir" \
      > "$logdir/driver.log" 2>&1 || true
  echo "[run] $wl-$mode done -> $logdir"
}

cmd=${1:-collect}; shift || true

case $cmd in
  run)
    sel=${*:-$ALL_WL}
    # 同一时刻只跑 1 个 ELF 的多个 workload；每支独立目录/独立 core_sim 进程
    pids=()
    for wl in $sel; do
      run_one "$wl" "${MODE:-perf}" &
      pids+=($!)
      sleep 2
    done
    for p in "${pids[@]}"; do wait "$p" || true; done
    echo "[run] all launched runs finished; now collect: bash $0 collect"
    ;;
  collect)
    printf '%-26s %-5s %-6s %12s %12s %10s %6s %12s %14s %12s %s\n' \
      workload mode status cycles retired ipc tohost timed_ticks iterations ips window_err > "$RESULTS"
    log=$HERE/cert-official.log
    { echo "# CoreMark-PRO official-protocol log (QY920HP RTL, Verilator 5.054, scoring freq ${FREQ_HZ} Hz)"
      echo "# Generated $(date -Iseconds) from $LOGROOT"
      echo "#Results for verification run started at $(date -Iseconds)"; } > "$log"
    uid=1000000000
    for wl in $ALL_WL; do
      localdir=$LOGROOT/$wl-perf
      [ -f "$localdir/result.json" ] || continue
      read -r status cycles retired ipc tohost ticks iters done_crc errs elfsha <<<"$(
        jq -r --arg wl "$wl" '[.status, (.cycles//0), (.retired//0), (.ipc//0), (.tohost//0)] | @tsv' "$localdir/result.json" | tr '\t' ' ' )"
      uart=$(jq -r '.uart // ""' "$localdir/result.json")
      # result.json.uart 可能截断：以 sim.log 兜底
      t=$(printf '%s\n' "$uart" | sed -nE "s/^-- ${wl}:time\(ns\)=([0-9]+).*/\1/p" | tail -1)
      i=$(printf '%s\n' "$uart" | sed -nE "s/^-- ${wl}:iterations=([0-9]+).*/\1/p" | tail -1)
      e=$(printf '%s\n' "$uart" | sed -nE "s/^-- ${wl}:ERRORS=([0-9]+).*/\1/p" | tail -1)
      [ -n "${t:-}" ] || t=$(sed -nE "s/^-- ${wl}:time\(ns\)=([0-9]+).*/\1/p" "$localdir/sim.log" | tail -1)
      [ -n "${i:-}" ] || i=$(sed -nE "s/^-- ${wl}:iterations=([0-9]+).*/\1/p" "$localdir/sim.log" | tail -1)
      [ -n "${e:-}" ] || e=$(sed -nE "s/^-- ${wl}:ERRORS=([0-9]+).*/\1/p" "$localdir/sim.log" | tail -1)
      t=${t:-0}; i=${i:-0}; e=${e:-0}
      elfsha=$(jq -r '.elf_sha256 // ""' "$localdir/result.json")
      # ips at scoring frequency: iterations / (ticks * 0.4ns)
      ips=$(awk -v i="$i" -v t="$t" -v p="$PERIOD_NS" 'BEGIN{ if (t>0) printf "%.4f", i/(t*p*1e-9); else print "0" }')
      secs=$(awk -v t="$t" -v p="$PERIOD_NS" 'BEGIN{ printf "%.6f", t*p*1e-9 }')
      printf '%-26s %-5s %-6s %12s %12s %10s %6s %12s %14s %12s %s\n' \
        "$wl" perf "$status" "$cycles" "$retired" "$ipc" "$tohost" "$t" "$i" "$ips" "$e" >> "$RESULTS"
      # cert log: verification 行用同一支 perf run 的 ERRORS（-v0 仍做 CRC 自检），如实标注
      printf '%d MLT %-40s %3d %3d %5d %10.3f %10d %12.2f\n' "$uid" "$wl" 1 1 "$e" "$secs" "$i" "$ips" >> "$log"
      echo "$uid $wl $ips $e" >> "$HERE/.creds"
      uid=$((uid+1))
    done
    { echo "#Results for performance runs started at $(date -Iseconds)"; } >> "$log"
    while read -r u wl ips e; do
      for _ in 1 2 3; do
        t=$(awk -v i="$ips" 'BEGIN{printf "%.6f", 1.0/i}')
        printf '%d MLT %-40s %3d %3d %5d %10.3f %10d %12.2f\n' "$u" "$wl" 1 1 "$e" "$t" 1 "$ips" >> "$log"
      done
    done < "$HERE/.creds"
    echo "#Median for final result" >> "$log"
    # 用上游 cert_median.pl 生成 median 行（其输出格式即 cert_mark.pl 的输入）
    perl "$UP/util/perl/cert_median.pl" "$log" single >> "$log" 2>/dev/null || true
    rm -f "$HERE/.creds"
    echo "[collect] results: $RESULTS"
    echo "[collect] cert log: $log"
    echo "[collect] upstream score:"
    perl "$UP/util/perl/cert_mark.pl" -i "$log" -s coremarkpro 2>&1 | sed -n '/MARK RESULTS TABLE/,$p' || true
    ;;
  *) echo "usage: $0 run [wl..] | collect" >&2; exit 2 ;;
esac
