#!/usr/bin/env bash
# run_boot.sh — SC-1-05 门命令：纯 RTL 仿真启动 Linux 到 init
#
# 用法：
#   bash utils/run_boot.sh                       # 默认 stage=init（等到 init 进程），40M 拍
#   bash utils/run_boot.sh --stage kernel        # 只到 "Linux version"（复现调试用）
#   bash utils/run_boot.sh --rebuild --threads 8
#   bash utils/run_boot.sh --img /tmp/PifSim/bootcur --max-cycles 40000000
#
# 契约（goal.tsv SC-1-05：`test -f logs/boot/latest/BOOT_LINUX_OK`）：
#   成功 = 仿真 PASS 且 uart.log 出现 `Run /init as init process`，此时写
#     logs/boot/latest/BOOT_LINUX_OK          门标记（含 cycles / rev / 镜像 sha）
#     logs/boot/latest/uart.log               串口全量
#     logs/boot/latest/sim.log                仿真日志（含 RESULT / perf）
#     logs/boot/latest/result.json            {status,stage,cycles,instret,mcause,...}
#   失败 = 不写 BOOT_LINUX_OK（旧标记先改名 .stale.<stamp>，避免旧证据冒充新证据），
#          写 result.json {status:"fail"}，exit 1。
#
# 组成：utils/run_boot_verilator.sh（tb_boot + boot_axi_ram + DPI 镜像装载）
# 镜像：默认 /tmp/PifSim/bootcur（fw_dynamic.elf 必须是 vanilla OpenSBI——含
#       `csrw 0x7f3`（SMPEN）的 f1 变体会在 0x8000_0424 触发 mcause=2 非法指令；
#       重建：bash verification/tb/integration/boot/opensbi/build-opensbi-vanilla.sh）
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)

STAGE=init
MAX_CYCLES=40000000
JOBS=${JOBS:-12}
THREADS=${THREADS:-8}
REBUILD=0
IMG=${BOOT_IMG:-/tmp/PifSim/bootcur}
OUT=${BOOT_OUT:-/tmp/bootcur/run_gate}
LOGDIR=${BOOT_LOGDIR:-$ROOT/logs/boot}
RUNNER=$HERE/run_boot_verilator.sh

while [ $# -gt 0 ]; do
  case "$1" in
    --stage)      STAGE=$2; shift 2 ;;
    --max-cycles) MAX_CYCLES=$2; shift 2 ;;
    --jobs)       JOBS=$2; shift 2 ;;
    --threads)    THREADS=$2; shift 2 ;;
    --img)        IMG=$2; shift 2 ;;
    --out-dir|--out) OUT=$2; shift 2 ;;
    --log-dir)    LOGDIR=$2; shift 2 ;;
    --rebuild)    REBUILD=1; shift ;;
    -h|--help)    sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "run_boot.sh: unknown arg $1" >&2; exit 2 ;;
  esac
done

case "$STAGE" in
  opensbi) WANT_PAT="OpenSBI v" ;;
  kernel)  WANT_PAT="Linux version" ;;
  init)    WANT_PAT="Run /init as init process" ;;
  *) echo "run_boot.sh: --stage must be opensbi|kernel|init" >&2; exit 2 ;;
esac

mkdir -p "$OUT" "$LOGDIR"
LATEST=$LOGDIR/latest
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
REV=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)

# 先让旧门标记失效（改名不删除），保证失败时不会残留旧 PASS 证据
if [ -f "$LATEST/BOOT_LINUX_OK" ]; then
  mkdir -p "$LOGDIR/stale"
  mv "$LATEST/BOOT_LINUX_OK" "$LOGDIR/stale/BOOT_LINUX_OK.$STAMP"
fi

# 镜像前置检查：缺件直接判失败（不浪费时间跑 40M 拍）
MISSING=()
for f in fw_dynamic.elf Image dtb.bin initramfs.cpio.gz; do
  [ -f "$IMG/$f" ] || MISSING+=("$f")
done
if [ ${#MISSING[@]} -ne 0 ]; then
  echo "run_boot.sh: 镜像缺件 $IMG: ${MISSING[*]}" >&2
  exit 2
fi

ARGS=(--stage "$STAGE" --max-cycles "$MAX_CYCLES" --jobs "$JOBS" --threads "$THREADS"
      --img "$IMG" --out-dir "$OUT")
[ "$REBUILD" -eq 1 ] && ARGS+=(--rebuild)

echo "[run_boot] stage=$STAGE want=\"$WANT_PAT\" img=$IMG out=$OUT rev=$REV"
echo "[run_boot] cmd: bash $RUNNER ${ARGS[*]}"
t0=$(date +%s.%N)
bash "$RUNNER" "${ARGS[@]}" 2>&1 | tee "$OUT/run_boot.log"
rc=${PIPESTATUS[0]}
t1=$(date +%s.%N)
wall=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.2f", b-a}')

# runner 的产物：$OUT/{sim.log,uart.log}（uart 为串口全量）
SIM=$OUT/sim.log
UART=$OUT/uart.log
[ -f "$UART" ] || UART=/dev/null

cycles=$(sed -n 's/^RESULT boot \(PASS\|FAIL\) \([0-9]*\)$/\2/p' "$SIM" 2>/dev/null | tail -1)
cycles=${cycles:-0}
drv=$(sed -n 's/^\[drv\] done //p' "$SIM" 2>/dev/null | tail -1)
getf() { printf '%s\n' "$drv" | sed -n "s/.*$1=\([^ ]*\).*/\1/p"; }
instret=$(getf instret); instret=${instret:-0}
mcause=$(getf mcause);   mcause=${mcause:-unknown}
uart_bytes=$(getf uart_bytes); uart_bytes=${uart_bytes:-0}

HAS_PAT=0
if grep -qF "$WANT_PAT" "$UART" 2>/dev/null; then HAS_PAT=1; fi
# init 阶段的门只认 init 行；opensbi/kernel 阶段用于调试，不写 BOOT_LINUX_OK
if [ "$rc" -eq 0 ] && [ "$HAS_PAT" -eq 1 ] && [ "$STAGE" = init ]; then
  STATUS=pass
else
  STATUS=fail
fi

mkdir -p "$LATEST"
cp -f "$SIM" "$LATEST/sim.log" 2>/dev/null || true
if [ -f "$OUT/uart.log" ]; then cp -f "$OUT/uart.log" "$LATEST/uart.log"; fi

sha() { [ -f "$1" ] && sha256sum "$1" | cut -d' ' -f1 || echo ""; }
FW_SHA=$(sha "$IMG/fw_dynamic.elf"); IMG_SHA=$(sha "$IMG/Image")
DTB_SHA=$(sha "$IMG/dtb.bin");      INITRD_SHA=$(sha "$IMG/initramfs.cpio.gz")
UART_TAIL=$(tail -c 400 "$LATEST/uart.log" 2>/dev/null | tr -d '\000' | tr '\r' ' ' | tr '\n' '|' | sed 's/"/\\"/g')

python3 - "$LATEST/result.json" <<PY
import json, sys
obj = {
  "status": "$STATUS",
  "stage": "$STAGE",
  "want_pattern": "$WANT_PAT",
  "pattern_seen": bool($HAS_PAT),
  "cycles": int("$cycles"),
  "instret": int("$instret"),
  "mcause": "$mcause",
  "uart_bytes": int("$uart_bytes"),
  "wall_s": float("$wall"),
  "rev": "$REV",
  "timestamp": "$STAMP",
  "images": {
    "dir": "$IMG",
    "fw_dynamic.elf": "$FW_SHA",
    "Image": "$IMG_SHA",
    "dtb.bin": "$DTB_SHA",
    "initramfs.cpio.gz": "$INITRD_SHA",
  },
  "uart_tail": """$UART_TAIL""",
}
json.dump(obj, open(sys.argv[1], "w"), indent=2, ensure_ascii=False)
PY

if [ "$STATUS" = pass ]; then
  {
    echo "BOOT_LINUX_OK"
    echo "stage=$STAGE cycles=$cycles instret=$instret uart_bytes=$uart_bytes"
    echo "timestamp=$STAMP rev=$REV"
    echo "uart: Run /init as init process"
    echo "result: logs/boot/latest/result.json"
  } > "$LATEST/BOOT_LINUX_OK"
  echo "[run_boot] PASS stage=$STAGE cycles=$cycles wall=${wall}s -> $LATEST/BOOT_LINUX_OK"
  exit 0
fi

echo "[run_boot] FAIL stage=$STAGE rc=$rc pattern_seen=$HAS_PAT cycles=$cycles wall=${wall}s" >&2
echo "[run_boot] uart tail:" >&2
tail -c 400 "$UART" 2>/dev/null >&2 || true
echo "[run_boot] details: $LATEST/result.json" >&2
exit 1
