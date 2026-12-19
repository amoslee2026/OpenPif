#!/usr/bin/env bash
# run_workload.sh — CoreMark-PRO 裸机 ELF 的 RTL/ISS 运行包装。
#
#   bash port/run_workload.sh rtl  build/lin-ver.elf  [max-cycles]
#   bash port/run_workload.sh iss  build/lin-ver.elf  [max-inst]
#
# RTL: utils/run_core_rtl.sh 真核 wrapper（pkg 源排前）+ +no_shadow_prf，
#      产物 logs/rtl_core/<scope>/<id>/，判据: result.json .status==pass 且
#      .uart 无 ",ERRORS," 且含 "Done,"。退出码 0=pass。
# ISS: models/model_v2/cmd/iss，快速拿 retired 与 UART 输出（口径 instret=cycles）。
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../" && pwd)
cd "$ROOT"
. "$ROOT/utils/paths.sh"

MODE=${1:?usage: run_workload.sh rtl|iss <elf> [limit]}
ELF=${2:?usage: run_workload.sh rtl|iss <elf> [limit]}
LIMIT=${3:-200000000}

[ -f "$ELF" ] || { echo "ELF not found: $ELF" >&2; exit 2; }
case "$ELF" in /*) ELFARG=$ELF ;; *) ELFARG=$ROOT/$ELF ;; esac

parse() { # $1=result.json $2=sim.log
python3 - "$1" "$2" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
uart = r.get("uart") or ""
# result.json.uart 可能有上限截断：Done/ERRORS 标记缺失时用 sim.log 全量兜底
if ("-- Done:" not in uart) and (":ERRORS=" not in uart):
    try:
        uart = uart + "\n" + open(sys.argv[2], encoding="utf-8", errors="replace").read()
    except OSError:
        pass
lines = uart.splitlines()
errs = [l for l in lines if ":ERRORS=" in l]
done = [l for l in lines if l.startswith("-- Done:")]
ticks = [l for l in lines if ":time(ns)=" in l]
print(f"status={r.get('status')} reason={r.get('reason')} tohost={r.get('tohost')}")
print(f"cycles={r.get('cycles')} retired={r.get('retired')} ipc={r.get('ipc')}")
for l in ticks: print("TICKS", l)
for l in errs:  print("ERRLINE", l)
for l in done:  print("DONE", l)
sys.exit(0 if (r.get("status") == "pass" and done and not errs) else 1)
PY
}

case "$MODE" in
iss)
  ISSBIN="$ROOT/temp/cmpro-iss"
  if [ ! -x "$ISSBIN" ]; then
    (cd "$ROOT/models/model_v2" && go build -o "$ISSBIN" ./cmd/iss)
  fi
  # ISS 对非 CoreMark workload 可能 exit 1（JSON 已先输出），不能按退出码判
  "$ISSBIN" --elf "$ELFARG" --max-inst "$LIMIT" --uart > "$ROOT/temp/coremark-pro-iss.json" || true
  python3 - "$ROOT/temp/coremark-pro-iss.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
uart = r.get("uart") or ""
lines = uart.splitlines()
errs = [l for l in lines if ":ERRORS=" in l]
done = [l for l in lines if l.startswith("-- Done:")]
print(f"iss_retired={r.get('retired')} tohost={r.get('tohost')} traps={r.get('traps')}")
for l in [x for x in lines if ":time(ns)=" in x]: print("TICKS", l)
for l in [x for x in lines if ":fails=" in x]: print("FAILS", l)
for l in errs: print("ERRLINE", l)
for l in done: print("DONE", l)
sys.exit(0 if (done and not errs) else 1)
PY
  ;;
rtl)
  # 每 ELF 独占 per-agent 目录（verification/tb/core README §1.2）：不设 WBS_LOG_ID 时
  # --per-agent 会退回共享 latest/，并行仿真会互相覆盖 result.json/sim.log。
  export WBS_LOG_ID="${WBS_LOG_ID:-cmp-$(basename "$ELF" .elf)}"
  LOG=$(python3 "$ROOT/utils/wbs_log.py" dir rtl_core --per-agent)
  export PATH="$QY_XPACK_TOOLCHAIN:$PATH"
  FILES="$(find "$ROOT/rtl" -name '*_pkg.sv' | sort) $(find "$ROOT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort)"
  # stdbuf 让长跑的 sim.log 行缓冲（否则 libc 全缓冲，数十分钟看不到进度）。
  stdbuf -oL -eL bash "$ROOT/utils/run_core_rtl.sh" --elf "$ELFARG" \
    --dut-src "$ROOT/verification/tb/core/openpif_core_dut_rtl.sv" \
    --rtl-extra "$FILES" --max-cycles "$LIMIT" --no-trace \
    --threads "${QY_CMPRO_THREADS:-8}" \
    $( [ "${QY_CMPRO_STRICT_SHADOW:-0}" = "1" ] || echo --plusarg +no_shadow_prf ) \
    --log-dir "$LOG"
  parse "$LOG/result.json" "$LOG/sim.log"
  echo "[run_workload] logs: $LOG"
  ;;
*)
  echo "unknown mode: $MODE (rtl|iss)" >&2; exit 2 ;;
esac
