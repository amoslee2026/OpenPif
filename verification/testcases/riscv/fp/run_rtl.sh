#!/usr/bin/env bash
# run_rtl.sh — 官方 RISC-V FP 回归（riscv-tests rv64uf/rv64ud/rv64uzfh）RTL 执行器
#
# 语料: ${QY_RISCV_TESTS:-$QY_REFS/tools/repos/riscv-tests}（只读，不改外部 checkout）
#       编译副本在 logs/act/work/riscv-fp/riscv-tests；ELF 落 logs/act/work/riscv-fp/elfs/<suite>/<name>.elf
#       rv64uf 11 + rv64ud 12 + rv64uzfh 11 = 34 个 *-p-* 测试
#       rv64uf/rv64ud 用 Xuantie $QY_TOOLCHAIN；rv64uzfh 用 xpack（Xuantie 不识字 .float16）
#       工作副本的 env/p/link.ld 换成 link.rvfp4k.ld：tohost 固定 0x8000_1000（IO 页），
#       代码从 0x8000_2000 起（上游 link.ld 下 rv64ud/move 的 .text.init 0x10bc 会把
#       tohost 推到 cacheable 0x8000_2000，TB 在 0x8000_1000 永远等不到 tohost 写）
#
# 产物: ${ACT_FP_OUT:-logs/act/rtl/fp}/latest/summary.json
#   { total, pass, fail, unsupported, cases:[...], git_head, rtl_fingerprint,
#     rtl_fingerprint_start, rtl_fingerprint_end, tree_changed_during_run, ... }
#   每例日志: <out>/cases/<suite>/<name>/{runner.log,sim.log,result.json}
#
# 退出码: 0 = 选中用例全 pass 且数量满足（默认全量须 total==34）；
#         1 = 有 fail/timeout 或数量不符；2 = 环境/工具链/编译失败；
#         3 = 运行期 RTL/仿真输入指纹变化（结果作废）。
#
# 用法:
#   bash verification/testcases/riscv/fp/run_rtl.sh
#   bash verification/testcases/riscv/fp/run_rtl.sh --jobs 8 --out logs/act/rtl/fp
#   bash verification/testcases/riscv/fp/run_rtl.sh --filter 'rv64ud/move' --max-cases 1
#   bash verification/testcases/riscv/fp/run_rtl.sh --rebuild
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../../../.." && pwd)
cd "$ROOT" || exit 2
. utils/paths.sh

OUT=${ACT_FP_OUT:-logs/act/rtl/fp}
WORK=${ACT_FP_WORK:-logs/act/work/riscv-fp}
JOBS=${ACT_FP_JOBS:-8}
MAXC=${ACT_FP_MAX_CYCLES:-2000000}
CASE_TIMEOUT=${ACT_FP_CASE_TIMEOUT:-600}
MAXCASES=${ACT_FP_MAX_CASES:-0}
FILTER=""
REBUILD=0
TOHOST_TARGET=0x80001000

usage() {
  sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --jobs)       JOBS=${2:?--jobs 需要参数}; shift 2 ;;
    --jobs=*)     JOBS=${1#*=}; shift ;;
    --out)        OUT=${2:?--out 需要参数}; shift 2 ;;
    --out=*)      OUT=${1#*=}; shift ;;
    --max-cycles) MAXC=${2:?--max-cycles 需要参数}; shift 2 ;;
    --max-cases)  MAXCASES=${2:?--max-cases 需要参数}; shift 2 ;;
    --filter)     FILTER=${2:?--filter 需要参数}; shift 2 ;;
    --timeout)    CASE_TIMEOUT=${2:?--timeout 需要参数}; shift 2 ;;
    --rebuild)    REBUILD=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "[riscv-fp] 未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
done

for _v in JOBS MAXC CASE_TIMEOUT MAXCASES; do
  case "${!_v}" in ''|*[!0-9]*) echo "[riscv-fp] ERROR: $_v 必须是非负整数: ${!_v}" >&2; exit 2 ;; esac
done
[ "$JOBS" -ge 1 ] || { echo "[riscv-fp] ERROR: --jobs 必须 >= 1" >&2; exit 2; }
[ "$MAXC" -ge 1 ] || { echo "[riscv-fp] ERROR: --max-cycles 必须 >= 1" >&2; exit 2; }
[ "$CASE_TIMEOUT" -ge 1 ] || { echo "[riscv-fp] ERROR: --timeout 必须 >= 1" >&2; exit 2; }

case "$OUT" in /*) ;; *) OUT="$ROOT/$OUT" ;; esac
case "$WORK" in /*) ;; *) WORK="$ROOT/$WORK" ;; esac

TESTS_ROOT=${QY_RISCV_TESTS:-$QY_REFS/tools/repos/riscv-tests}
[ -d "$TESTS_ROOT/isa" ] || {
  echo "[riscv-fp] ERROR: riscv-tests 不存在: $TESTS_ROOT/isa（QY_RISCV_TESTS=$TESTS_ROOT）" >&2
  exit 2
}

XUANTIE_BIN="$QY_TOOLCHAIN/bin"
[ -x "$XUANTIE_BIN/riscv64-unknown-elf-gcc" ] || {
  echo "[riscv-fp] ERROR: 缺 Xuantie 工具链: $XUANTIE_BIN/riscv64-unknown-elf-gcc（QY_TOOLCHAIN=$QY_TOOLCHAIN）" >&2
  exit 2
}
XUANTIE_NM="$XUANTIE_BIN/riscv64-unknown-elf-nm"
[ -x "$XUANTIE_NM" ] || {
  echo "[riscv-fp] ERROR: 缺 Xuantie nm: $XUANTIE_NM" >&2
  exit 2
}

find_xpack_bin() {
  local cand
  if [ -n "${QY_XPACK_TOOLCHAIN:-}" ] && [ -x "$QY_XPACK_TOOLCHAIN/riscv-none-elf-gcc" ]; then
    printf '%s\n' "$QY_XPACK_TOOLCHAIN"; return 0
  fi
  if [ -n "${QY_XPACK_TOOLCHAIN:-}" ] && [ -x "$QY_XPACK_TOOLCHAIN/bin/riscv-none-elf-gcc" ]; then
    printf '%s\n' "$QY_XPACK_TOOLCHAIN/bin"; return 0
  fi
  for cand in "$QY_REFS"/tools/toolchain/xpack-riscv-none-elf-gcc-*/bin; do
    if [ -x "$cand/riscv-none-elf-gcc" ]; then
      printf '%s\n' "$cand"; return 0
    fi
  done
  return 1
}
XPACK_BIN=$(find_xpack_bin) || {
  echo "[riscv-fp] ERROR: 缺 xpack 工具链（需要 riscv-none-elf-gcc；设 QY_XPACK_TOOLCHAIN=<bin> 或放置 $QY_REFS/tools/toolchain/xpack-riscv-none-elf-gcc-*/bin）" >&2
  exit 2
}

for _c in verilator python3 rsync make timeout od; do
  command -v "$_c" >/dev/null 2>&1 || { echo "[riscv-fp] ERROR: 缺命令 $_c" >&2; exit 2; }
done

mkdir -p "$WORK/elfs" "$OUT/cases" "$OUT/work" || exit 2

# ---- 只读源 -> 工作副本（排除 .git；--delete 保证每次从源重编译）----------------
rsync -a --delete --exclude '.git' "$TESTS_ROOT/" "$WORK/riscv-tests/" || {
  echo "[riscv-fp] ERROR: rsync 工作副本失败: $TESTS_ROOT -> $WORK/riscv-tests" >&2
  exit 2
}
SRC="$WORK/riscv-tests"
cp -f "$HERE/link.rvfp4k.ld" "$SRC/env/p/link.ld" || {
  echo "[riscv-fp] ERROR: 无法安装 link.rvfp4k.ld 到工作副本" >&2
  exit 2
}

TESTS_REV=$(git -C "$TESTS_ROOT" rev-parse HEAD 2>/dev/null || true)
if [ -n "$(git -C "$TESTS_ROOT" status --porcelain 2>/dev/null || true)" ]; then
  TESTS_DIRTY=1
else
  TESTS_DIRTY=0
fi

# ---- 编译并 staging（rv64uf/rv64ud: Xuantie；rv64uzfh: xpack）------------------
SUITES=(rv64uf rv64ud rv64uzfh)
declare -A SUITE_PREFIX=(
  [rv64uf]=riscv64-unknown-elf-
  [rv64ud]=riscv64-unknown-elf-
  [rv64uzfh]=riscv-none-elf-
)
declare -A SUITE_BIN=(
  [rv64uf]="$XUANTIE_BIN"
  [rv64ud]="$XUANTIE_BIN"
  [rv64uzfh]="$XPACK_BIN"
)
declare -a ALL_CASES=()

for s in "${SUITES[@]}"; do
  [ -d "$SRC/isa/$s" ] || { echo "[riscv-fp] ERROR: 缺套件目录 $SRC/isa/$s" >&2; exit 2; }
  mapfile -t S_FILES < <(find "$SRC/isa/$s" -maxdepth 1 -type f -name '*.S' -printf '%f\n' | sort)
  [ "${#S_FILES[@]}" -gt 0 ] || { echo "[riscv-fp] ERROR: $SRC/isa/$s 下没有 .S" >&2; exit 2; }
  targets=()
  names=()
  for sf in "${S_FILES[@]}"; do
    name=${sf%.S}
    names+=("$name")
    targets+=("$s-p-$name")
  done
  echo "[riscv-fp] compile $s: ${#targets[@]} tests (RISCV_PREFIX=${SUITE_PREFIX[$s]}, bin=${SUITE_BIN[$s]})"
  if ! PATH="${SUITE_BIN[$s]}:$PATH" make -B -C "$SRC/isa" XLEN=64 \
       RISCV_PREFIX="${SUITE_PREFIX[$s]}" "${targets[@]}" \
       > "$OUT/work/build-$s.log" 2>&1; then
    echo "[riscv-fp] ERROR: $s 编译失败（详见 $OUT/work/build-$s.log）" >&2
    tail -40 "$OUT/work/build-$s.log" >&2
    exit 2
  fi
  mkdir -p "$WORK/elfs/$s"
  for name in "${names[@]}"; do
    el="$SRC/isa/$s-p-$name"
    if [ ! -s "$el" ]; then
      echo "[riscv-fp] ERROR: 缺编译产物 $el" >&2
      exit 2
    fi
    if [ "$(od -An -tx1 -N4 "$el" | tr -d ' \n')" != "7f454c46" ]; then
      echo "[riscv-fp] ERROR: 编译产物不是 ELF: $el" >&2
      exit 2
    fi
    th_hex=$("$XUANTIE_NM" "$el" 2>/dev/null | awk '$3=="tohost"{print $1; exit}')
    th_norm=$(printf '%s' "$th_hex" | sed 's/^0*//')
    if [ "$th_norm" != "80001000" ]; then
      echo "[riscv-fp] ERROR: $s/$name tohost=0x${th_norm:-?}（期望 0x80001000）；link.rvfp4k.ld 未生效" >&2
      exit 2
    fi
    cp -f "$el" "$WORK/elfs/$s/$name.elf"
    ALL_CASES+=("$s/$name")
  done
done
CORPUS_TOTAL=${#ALL_CASES[@]}
echo "[riscv-fp] staged $CORPUS_TOTAL ELFs -> $WORK/elfs"

# ---- 选择用例（--filter / --max-cases）----------------------------------------
MAP="$OUT/work/selected.txt"
: > "$MAP"
for rel in "${ALL_CASES[@]}"; do
  suite=${rel%%/*}
  name=${rel#*/}
  if [ -n "$FILTER" ]; then
    hit=0
    case "$suite/$name" in $FILTER) hit=1 ;; esac
    case "$suite/$name.elf" in $FILTER) hit=1 ;; esac
    case "$name" in $FILTER) hit=1 ;; esac
    [ "$hit" -eq 1 ] || continue
  fi
  echo "$rel" >> "$MAP"
done
SEL_TOTAL=$(wc -l < "$MAP")
[ "$SEL_TOTAL" -gt 0 ] || {
  echo "[riscv-fp] ERROR: 没有选中用例（filter='$FILTER'）" >&2
  exit 2
}
if [ "$MAXCASES" -gt 0 ]; then
  head -n "$MAXCASES" "$MAP" > "$MAP.trim"
  mv -f "$MAP.trim" "$MAP"
fi
TOTAL=$(wc -l < "$MAP")
if [ -z "$FILTER" ] && [ "$MAXCASES" -eq 0 ]; then
  FULL_RUN=1
else
  FULL_RUN=0
fi
echo "[riscv-fp] selected $TOTAL / $CORPUS_TOTAL (filter='${FILTER:-*}' max_cases=$MAXCASES full_run=$FULL_RUN)"

# ---- RTL 文件表（仿真视图：DC 黑盒桩换成行为模型，再过滤到 rtl/）--------------
python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop \
    --out "$OUT/work/filelist.raw.f" >/dev/null || {
  echo "[riscv-fp] ERROR: gen_filelist 失败" >&2
  exit 2
}
sed 's#^utils/synth/openpif_sram_model_stub.sv$#rtl/mem/openpif_sram_model.sv#' \
    "$OUT/work/filelist.raw.f" | grep '^rtl/' > "$OUT/work/rtl_files.f"
[ -s "$OUT/work/rtl_files.f" ] || { echo "[riscv-fp] ERROR: 空 RTL 文件表" >&2; exit 2; }
grep -qx 'rtl/mem/openpif_sram_model.sv' "$OUT/work/rtl_files.f" || {
  echo "[riscv-fp] ERROR: RTL 文件表缺 rtl/mem/openpif_sram_model.sv（stub 替换失败）" >&2
  exit 2
}
if grep -q 'openpif_sram_model_stub' "$OUT/work/rtl_files.f"; then
  echo "[riscv-fp] ERROR: RTL 文件表仍含 utils/ 下的 sram stub" >&2
  exit 2
fi
RTL_EXTRA=$(tr '\n' ' ' < "$OUT/work/rtl_files.f")

# ---- 启动时冻结口径 -----------------------------------------------------------
START_HEAD=$(git rev-parse HEAD 2>/dev/null || true)
START_FP=$(bash utils/rtl_fingerprint.sh 2>/dev/null || true)
START_SIMH=$(python3 utils/sim_inputs_hash.py 2>/dev/null || true)
echo "[riscv-fp] freeze: head=${START_HEAD:0:8} fp=${START_FP:0:8} simh=${START_SIMH:0:8}"

XUANTIE_VER=$("$XUANTIE_BIN/riscv64-unknown-elf-gcc" --version 2>/dev/null | head -1 || true)
XPACK_VER=$("$XPACK_BIN/riscv-none-elf-gcc" --version 2>/dev/null | head -1 || true)
VERILATOR_VER=$(verilator --version 2>/dev/null | head -1 || true)

BUILD_DIR="$WORK/build"
RC_TSV="$OUT/work/rc.tsv"

# ---- 逐例运行 -----------------------------------------------------------------
run_one() {
  local rel=$1
  local suite=${rel%%/*}
  local name=${rel#*/}
  local logdir="$OUT/cases/$suite/$name"
  local rc=0
  mkdir -p "$logdir"
  [ -f "$logdir/result.json" ] && mv -f "$logdir/result.json" "$logdir/result.prev.json" 2>/dev/null || true
  local -a argv=(
    --elf "$WORK/elfs/$suite/$name.elf"
    --dut-src verification/tb/core/openpif_core_dut_rtl.sv
    --rtl-extra "$RTL_EXTRA"
    --plusarg "+tohost=$TOHOST_TARGET"
    --max-cycles "$MAXC"
    --no-trace
    --jobs "$JOBS"
    --log-dir "$logdir"
    --build-dir "$BUILD_DIR"
  )
  [ "$REBUILD" = "1" ] && argv+=(--rebuild)
  timeout "$CASE_TIMEOUT" bash "$ROOT/utils/run_core_rtl.sh" "${argv[@]}" \
      > "$logdir/runner.log" 2>&1 || rc=$?
  printf '%s\t%s\n' "$rel" "$rc" >> "$RC_TSV"
}
export -f run_one
export ROOT WORK OUT RTL_EXTRA MAXC JOBS CASE_TIMEOUT TOHOST_TARGET BUILD_DIR REBUILD RC_TSV

: > "$RC_TSV"
FIRST=$(head -n 1 "$MAP")
echo "[riscv-fp] warm-up build/run: $FIRST"
run_one "$FIRST"
if [ "$TOTAL" -gt 1 ]; then
  tail -n +2 "$MAP" | xargs -r -P "$JOBS" -I{} bash -c 'run_one "$@"' _ {}
fi

# ---- 汇总 ---------------------------------------------------------------------
export ACT_FP_OUT_ABS="$OUT" ACT_FP_WORK_ABS="$WORK"
export ACT_FP_CORPUS_TOTAL="$CORPUS_TOTAL" ACT_FP_SELECTED_TOTAL="$TOTAL" ACT_FP_FULL_RUN="$FULL_RUN"
export ACT_FP_TESTS_ROOT="$TESTS_ROOT" ACT_FP_TESTS_REV="$TESTS_REV" ACT_FP_TESTS_DIRTY="$TESTS_DIRTY"
export ACT_FP_XUANTIE_BIN="$XUANTIE_BIN" ACT_FP_XUANTIE_VER="$XUANTIE_VER"
export ACT_FP_XPACK_BIN="$XPACK_BIN" ACT_FP_XPACK_VER="$XPACK_VER"
export ACT_FP_VERILATOR_VER="$VERILATOR_VER"
export ACT_FP_START_HEAD="$START_HEAD" ACT_FP_START_FP="$START_FP" ACT_FP_START_SIMH="$START_SIMH"
export ACT_FP_MAXC="$MAXC" ACT_FP_JOBS="$JOBS" ACT_FP_CASE_TIMEOUT="$CASE_TIMEOUT"
export ACT_FP_TOHOST="$TOHOST_TARGET" ACT_FP_BUILD_DIR="$BUILD_DIR" ACT_FP_REBUILD="$REBUILD"
export ACT_FP_FILTER="$FILTER" ACT_FP_MAXCASES="$MAXCASES"
export ACT_FP_SELECTED_FILE="$MAP" ACT_FP_RC_FILE="$RC_TSV"

python3 - <<'PY'
import datetime, json, os, subprocess, sys
from pathlib import Path

def env(k, d=''):
    v = os.environ.get(k)
    return d if v is None else v

out = Path(env('ACT_FP_OUT_ABS'))
work = Path(env('ACT_FP_WORK_ABS'))
selected = [l.strip() for l in Path(env('ACT_FP_SELECTED_FILE')).read_text().splitlines() if l.strip()]

rcs = {}
rc_path = Path(env('ACT_FP_RC_FILE'))
if rc_path.is_file():
    for ln in rc_path.read_text().splitlines():
        p = ln.split('\t')
        if len(p) >= 2:
            try:
                rcs[p[0]] = int(p[1])
            except ValueError:
                rcs[p[0]] = -1

cases = []
for rel in selected:
    suite, name = rel.split('/', 1)
    logdir = out / 'cases' / suite / name
    rec = {}
    rj = logdir / 'result.json'
    if rj.is_file():
        try:
            rec = json.loads(rj.read_text())
        except Exception:
            rec = {}
    rc = rcs.get(rel)
    if rc is None:
        status = 'fail'
    elif rc == 124:
        status = 'timeout'
    elif rc == 0 and rec.get('status') == 'pass':
        status = 'pass'
    else:
        status = 'fail'
    reason = rec.get('reason') or ('missing_rc' if rc is None else ('timeout' if rc == 124 else 'runner_rc_%d' % rc))
    cases.append({
        'name': name,
        'suite': suite,
        'path': rel,
        'status': status,
        'rc': rc if rc is not None else -1,
        'cycles': rec.get('cycles'),
        'retired': rec.get('retired'),
        'tohost': rec.get('tohost_hex'),
        'tohost_value': rec.get('tohost'),
        'reason': reason,
        'elf_sha256': rec.get('elf_sha256'),
        'log': str(logdir / 'runner.log'),
    })

npass = sum(1 for c in cases if c['status'] == 'pass')
nfail = sum(1 for c in cases if c['status'] in ('fail', 'timeout'))
nuns = 0  # 所有选中用例都是已编译、带 tohost 的 riscv-tests *-p-* ELF；缺编译会 exit 2

def sh(cmd):
    p = subprocess.run(cmd, shell=True, stdout=subprocess.PIPE,
                       stderr=subprocess.DEVNULL, universal_newlines=True)
    return p.stdout.strip() if p.returncode == 0 else ''

end_head = sh('git rev-parse HEAD')
end_fp = sh('bash utils/rtl_fingerprint.sh')
end_simh = sh('python3 utils/sim_inputs_hash.py')
start_head = env('ACT_FP_START_HEAD')
start_fp = env('ACT_FP_START_FP')
start_simh = env('ACT_FP_START_SIMH')
tree_changed = bool((start_fp and end_fp and start_fp != end_fp) or
                    (start_simh and end_simh and start_simh != end_simh))
if tree_changed:
    print('[riscv-fp] ERROR: 仿真输入在运行期变化 (simh %s->%s, fp %s->%s)：结果作废，请在冻结树重跑。'
          % (start_simh[:8], end_simh[:8], start_fp[:8], end_fp[:8]))
elif start_head and end_head and start_head != end_head:
    print('[riscv-fp] NOTE: HEAD 运行期漂移 (%s->%s)，按 rtl/verification 内容指纹判定证据有效性'
          % (start_head[:8], end_head[:8]))

elf_counts = {}
for suite in ('rv64uf', 'rv64ud', 'rv64uzfh'):
    d = work / 'elfs' / suite
    elf_counts[suite] = len(list(d.glob('*.elf'))) if d.is_dir() else 0

suite_counts = {}
for c in cases:
    suite_counts[c['suite']] = suite_counts.get(c['suite'], 0) + 1

full_run = env('ACT_FP_FULL_RUN') == '1'
corpus_total = int(env('ACT_FP_CORPUS_TOTAL') or 0)
selected_total = int(env('ACT_FP_SELECTED_TOTAL') or 0)
if full_run:
    count_ok = (len(cases) == 34 and corpus_total == 34)
else:
    count_ok = (len(cases) == selected_total and selected_total > 0)

summary = {
    'dut': 'rtl',
    'suite': 'riscv-tests-fp',
    'generated_at': datetime.datetime.now().astimezone().isoformat(timespec='seconds'),
    'git_head': end_head or start_head,
    'rtl_fingerprint': end_fp or start_fp,
    'rtl_fingerprint_start': start_fp,
    'rtl_fingerprint_end': end_fp,
    'rtl_head_start': start_head,
    'rtl_head_end': end_head,
    'tree_changed_during_run': tree_changed,
    'sim_inputs_hash_start': start_simh,
    'sim_inputs_hash_end': end_simh,
    'tests_root': env('ACT_FP_TESTS_ROOT'),
    'tests_rev': env('ACT_FP_TESTS_REV'),
    'tests_dirty': env('ACT_FP_TESTS_DIRTY') == '1',
    'work_dir': str(work),
    'out_dir': str(out),
    'build_dir': env('ACT_FP_BUILD_DIR'),
    'toolchains': {
        'xuantie_bin': env('ACT_FP_XUANTIE_BIN'),
        'xuantie_version': env('ACT_FP_XUANTIE_VER'),
        'xpack_bin': env('ACT_FP_XPACK_BIN'),
        'xpack_version': env('ACT_FP_XPACK_VER'),
        'verilator_version': env('ACT_FP_VERILATOR_VER'),
    },
    'tohost_target': env('ACT_FP_TOHOST'),
    'max_cycles': int(env('ACT_FP_MAXC') or 0),
    'jobs': int(env('ACT_FP_JOBS') or 0),
    'case_timeout_s': int(env('ACT_FP_CASE_TIMEOUT') or 0),
    'rebuild': env('ACT_FP_REBUILD') == '1',
    'filter': env('ACT_FP_FILTER') or None,
    'max_cases': int(env('ACT_FP_MAXCASES') or 0),
    'full_run': full_run,
    'corpus_total': corpus_total,
    'corpus_suite_counts': elf_counts,
    'suite_counts': suite_counts,
    'expected_total': 34 if full_run else selected_total,
    'count_ok': count_ok,
    'total': len(cases),
    'pass': npass,
    'fail': nfail,
    'unsupported': nuns,
    'cases': cases,
}

latest = out / 'latest'
latest.mkdir(parents=True, exist_ok=True)
summary_path = latest / 'summary.json'
summary_path.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + '\n')

for c in cases:
    if c['status'] != 'pass':
        print('[riscv-fp] FAIL %s status=%s rc=%s reason=%s cycles=%s log=%s'
              % (c['path'], c['status'], c['rc'], c['reason'], c['cycles'], c['log']))
print('[riscv-fp] SUMMARY total=%d pass=%d fail=%d unsupported=%d full_run=%s count_ok=%s -> %s'
      % (len(cases), npass, nfail, nuns, full_run, count_ok, summary_path))

if tree_changed:
    sys.exit(3)
sys.exit(0 if (nfail == 0 and nuns == 0 and count_ok) else 1)
PY
summary_rc=$?
exit "$summary_rc"
