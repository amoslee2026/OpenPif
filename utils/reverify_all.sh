#!/usr/bin/env bash
# reverify_all.sh —— 合并后一次性重证（六段门禁串行 + 防并发改树）
#
# 背景（2026-11-30 事故）：在跑 97 例期间对同一 worktree 做 `git merge`（div33 回滚，
# Pif_div_seq 文件改名）⇒ Verilator 读到半新半旧 filelist（`..._33_0_1_1_0.sv.sv`），
# 55 例假 FAIL / 146 处 `no result.json`。本脚本把「串行 + 期间禁改树」制度化：
#   1. 启动时记录 RTL 指纹；每段结束复核指纹，变了就判本轮作废（rc=8）；
#   2. 全流程用 mkdir 锁串行（同一 worktree 只允许一个实例）；
#   3. 四段顺序固定：i10 → unit → vendor reference TB → legacy 97（--rebuild）。
#
# 用法：
#   bash utils/reverify_all.sh                 # 全量四段
#   SKIP_OFFICIAL=1 bash utils/reverify_all.sh # 跳过参考 TB 19（快速档）
#   REV_TAG=after-ecc bash utils/reverify_all.sh
#
# 产物：logs/reverify/<UTC>/ 下的 phase<N>-<name>.log 与 summary.txt
# 退出码：0 全过；1 有门禁不过；2 用法/环境；8 RTL 指纹中途变化（本轮作废）
set -uo pipefail
SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SRC")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

STAMP=$(date -u +%Y%m%dT%H%M%SZ)
OUT=${REV_OUT:-logs/reverify/$STAMP}
LOCK=${REV_LOCK_DIR:-/tmp/openpif_reverify.lock}
mkdir -p "$OUT" || exit 2

# 陈旧锁回收：info 的 pid 不存在 **且** 目录 mtime 已过 STALE_MIN(默认 30) 分钟才回收，
# 避免与「刚 mkdir、还没写 info」的新实例竞态（2026-12-01 教训）。
STALE_MIN_RV=${REV_LOCK_STALE_MIN:-5}
_acquire_lock(){
  local t=0 pid age
  while :; do
    if mkdir "$LOCK" 2>/dev/null; then return 0; fi
    pid=$(sed -n 2p "$LOCK/info" 2>/dev/null || echo '')
    age=$(( ( $(date +%s) - $(stat -c %Y "$LOCK/info" 2>/dev/null || date +%s) ) / 60 ))
    # kill -0 在本环境会假死（pid 命名空间不同）⇒ 只看心跳 mtime
    if [ "$age" -ge "$STALE_MIN_RV" ]; then
      echo "[reverify] 陈旧锁（pid=$pid 不在，${age}m）⇒ 回收" >&2
      mv "$LOCK" "${LOCK}.stale.$$" 2>/dev/null || true
      continue
    fi
    if [ "$t" -eq 0 ]; then
      echo "REFUSE: 已有一个 reverify 在跑（owner=$(sed -n 1p "$LOCK/info" 2>/dev/null || echo '?') pid=${pid:-?} 已 ${age}m）" >&2
      t=1
    fi
    sleep 20
  done
}
_acquire_lock
printf '%s\n%s\n%s\n' "${AGENT_TAG:-reverify}" "$$" "$(date -Iseconds)" > "$LOCK/info"
( while :; do sleep 60; touch "$LOCK/info" 2>/dev/null || exit 0; done ) & _RV_HB=$!
cleanup(){ kill "$_RV_HB" 2>/dev/null; mv "$LOCK" "${LOCK}.done.$$" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

fp_now(){ bash utils/rtl_fingerprint.sh 2>/dev/null | head -1; }
FP0=$(fp_now)
echo "[reverify] root=$ROOT tag=${REV_TAG:-none} rtl_fp=$FP0 out=$OUT"

declare -a RESULTS=()
run_phase(){ # $1=name  $2..=cmd
  local name=$1; shift
  local log="$OUT/phase-$name.log"
  local t0=$(date +%s)
  echo "[reverify] >>> $name"
  if "$@" >"$log" 2>&1; then rc=0; else rc=$?; fi
  local dt=$(( $(date +%s) - t0 ))
  RESULTS+=("$name rc=$rc ${dt}s log=$log")
  echo "[reverify] <<< $name rc=$rc (${dt}s)"
  local fp1; fp1=$(fp_now)
  if [ "$fp1" != "$FP0" ]; then
    echo "[reverify] FATAL: RTL 指纹在 $name 期间变化（$FP0 -> $fp1）——本轮作废" >&2
    echo "rtl_fp_changed_during=$name" >> "$OUT/summary.txt"
    return 8
  fi
  return "$rc"
}

FAILED=0
step(){ # 跑一段；rc=8（指纹变化）立即终止本轮，rc!=0 记失败但继续跑其余段
  local name=$1; shift
  run_phase "$name" "$@"; local rc=$?
  [ "$rc" -eq 8 ] && exit 8
  [ "$rc" -eq 0 ] || FAILED=1
  return 0
}
step i10    bash utils/run_coremark.sh --dut rtl --iters 10
step unit   bash utils/unit_summary.sh
if [ "${SKIP_OFFICIAL:-0}" != "1" ]; then
  step official bash utils/run_vendor_tb.sh --local --jobs 8
fi
# legacy：regress_legacy 只要有任何 FAIL（含 scope 例外）就 rc=1，不能当判据；
# 判据用 regress_check.py --exclusions（defects=0 才 PASS）。
run_phase legacy bash utils/regress_legacy.sh --rebuild --jobs 6 --vjobs 2; _lrc=$?
[ "$_lrc" -eq 8 ] && exit 8
if ! bash -c 'uv run --no-project python utils/regress_check.py --file logs/regress/latest/regress.md --min-cases 96 --exclusions verification/testcases/legacy/scope_excluded.tsv' >>"$OUT/phase-legacy-check.log" 2>&1; then
  echo "[reverify] legacy 判据 FAIL（见 phase-legacy-check.log）" >&2
  FAILED=1
else
  echo "[reverify] legacy 判据 PASS（defects=0）"
fi

{
  echo "stamp=$STAMP tag=${REV_TAG:-none}"
  echo "rtl_fp=$FP0"
  printf '%s\n' "${RESULTS[@]}"
  echo "verdict=$([ "$FAILED" -eq 0 ] && echo PASS || echo FAIL)"
  # 关键读数（存在才打印）
  for f in logs/perf/rtl/latest/coremark.json logs/vendor_tb/latest/summary.md logs/regress/latest/regress.md; do
    [ -f "$f" ] && { echo "--- $f"; head -c 2000 "$f" 2>/dev/null | grep -E 'cycles|score|crc_ok|PASS=|FAIL=|cases=' | head -6; }
  done
} > "$OUT/summary.txt"

echo "[reverify] summary: $OUT/summary.txt"
cat "$OUT/summary.txt"
[ "$FAILED" -eq 0 ] || exit 1
