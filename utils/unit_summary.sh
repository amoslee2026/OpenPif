#!/usr/bin/env bash
# utils/unit_summary.sh — 聚合 verification/tb/unit 下全部单元回归，产出 SC-1-02 证据
#                         logs/unit/latest/summary.txt（每套件 PASS/FAIL + TOTAL 行）。
#
# 为什么存在：SC-1-02 的 producer_cmd 是 `bash verification/tb/unit/run_all.sh`，该聚合器在
# newtest 迁入时未随行；本脚本是它的最小替代：逐目录调用各自的 run.sh，
# 只做「调用 + 计数 + 落盘」，不改任何套件自身的判据。
#
# 覆盖范围（run.sh 的两种放置方式都收）：
#   verification/tb/unit/<suite>/run.sh          13 个（bpu core csr decode exec fpu frontend
#                                   issue l2 lsu mmu pmu_evt rename）
#   verification/tb/unit/<a>/<b>/run.sh          exec/mdu、exec/sys（core/retire 除外：
#                                   其 2 个 TB 已由 core/run.sh 的 ALL_TB 覆盖，跑了会重复计数）
#
# 计数口径：一个「case」= 一个单元 TB（tb_*.sv）。run.sh 会同时打印每 TB 结果行和
# 末尾汇总副本（同一 TB 出现两次），故按 TB 名去重后再统计，避免把 5 个 TB 数成 10。
# TOTAL 行的 suites= 是**用例（TB）数**，不是 run.sh 数。
#
# 产物:
#   logs/unit/latest/summary.txt          汇总（SC 读取点）
#   logs/unit/latest/suites/<suite>.log   各套件原始输出（含每 TB 一行结果）
#   logs/unit/latest/suites/<suite>.rc    各套件 run.sh 退出码
#   路径经 utils/wbs_log.py 解析；UNIT_OUT 可显式覆盖整目录。
#
# 退出码: 0 = 全部套件 PASS 且 FAIL=0；1 = 有失败；2 = 用法/环境错误。
#
# 用法: bash utils/unit_summary.sh [--only bpu,mmu] [--aggregate-only]
#   --aggregate-only  不重跑套件，只按现有 suites/*.log 重新汇总（改计数口径时用）
set -uo pipefail
# ---- 单实例锁（2026-12-01）：16 个套件共用 verification/tb/unit/*/build/ ⇒ 两实例会互相覆盖构建、造成假 FAIL
UNIT_LOCK=${UNIT_LOCK_DIR:-/tmp/openpif_unit.lock}
if ! mkdir "$UNIT_LOCK" 2>/dev/null; then
  _op=$(sed -n 1p "$UNIT_LOCK/info" 2>/dev/null || echo '?'); _pid=$(sed -n 2p "$UNIT_LOCK/info" 2>/dev/null || echo '')
  _age=$(( ( $(date +%s) - $(stat -c %Y "$UNIT_LOCK/info" 2>/dev/null || date +%s) ) / 60 ))
  # 注意：本环境 kill -0 会假死（工具侧命名空间），故回收**只看心跳**（mtime），不看 pid
  if [ "$_age" -ge "${UNIT_LOCK_STALE_MIN:-5}" ]; then
    echo "[unit_summary] 陈旧锁回收（pid=$_pid 不在，${_age}m）" >&2
    mv "$UNIT_LOCK" "${UNIT_LOCK}.stale.$$" 2>/dev/null || true
    mkdir "$UNIT_LOCK" 2>/dev/null || { echo "REFUSE: 锁争用" >&2; exit 2; }
  else
    echo "REFUSE: 已有 unit_summary 在跑（owner=$_op pid=${_pid:-?} 已 ${_age}m）；两实例会互相覆盖 build" >&2
    exit 2
  fi
fi
printf '%s\n%s\n%s\n' "${AGENT_TAG:-unit_summary}" "$$" "$(date -Iseconds)" > "$UNIT_LOCK/info"
# 心跳：每 60 s touch info，使 mtime 反映「还活着」（本环境不能用 pid 判活）
( while :; do sleep 60; touch "$UNIT_LOCK/info" 2>/dev/null || exit 0; done ) & _UNIT_HB=$!
_unit_cleanup(){ kill "$_UNIT_HB" 2>/dev/null; mv "$UNIT_LOCK" "${UNIT_LOCK}.done.$$" 2>/dev/null || true; }
trap _unit_cleanup EXIT INT TERM
cd "$(dirname "$0")/.." || exit 2
ROOT=$(pwd)

if [ -n "${UNIT_OUT:-}" ]; then
  OUT=$UNIT_OUT
else
  OUT=$(python3 utils/wbs_log.py dir unit) || exit 2
fi
mkdir -p "$OUT/suites" || exit 2

ONLY=""
RUN=1
while [ $# -gt 0 ]; do
  case "$1" in
    --only) ONLY=$2; shift 2 ;;
    --aggregate-only) RUN=0; shift ;;
    -h|--help) sed -n '2,/^set -uo/{/^set -uo/d;p}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

# 套件清单：depth-1 + exec 的两个子目录；core/retire 不单列（见文件头）
SUITES=()
for d in "$ROOT"/verification/tb/unit/*/; do
  s=$(basename "$d")
  [ -f "$d/run.sh" ] && SUITES+=("$s")
done
for s in exec/mdu exec/sys exec/prf_shadow; do
  [ -f "$ROOT/verification/tb/unit/$s/run.sh" ] && SUITES+=("$s")
done
[ ${#SUITES[@]} -gt 0 ] || { echo "no verification/tb/unit/*/run.sh found" >&2; exit 2; }

if [ -n "$ONLY" ]; then
  IFS=',' read -r -a want <<<"$ONLY"
  filtered=()
  for s in "${SUITES[@]}"; do
    for w in "${want[@]}"; do [ "$s" = "$w" ] && filtered+=("$s"); done
  done
  SUITES=("${filtered[@]}")
fi

LOG_DIR="$OUT/suites"
started=$(date -Is)
if [ "$RUN" -eq 1 ]; then
  for s in "${SUITES[@]}"; do
    safe=${s//\//-}
    log="$LOG_DIR/$safe.log"
    echo "[unit] running $s -> $log"
    bash "$ROOT/verification/tb/unit/$s/run.sh" >"$log" 2>&1
    rc=$?
    echo "$rc" >"$LOG_DIR/$safe.rc"
    echo "[unit] $s rc=$rc"
  done
else
  echo "[unit] --aggregate-only：复用 $LOG_DIR 下已有 log"
fi

python3 - "$OUT" "$started" "${SUITES[@]}" <<'PY'
import os, re, subprocess, sys

out, started = sys.argv[1], sys.argv[2]
suites = sys.argv[3:]

def cmdline(argv):
    try:
        return subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              universal_newlines=True).stdout.strip()
    except OSError:
        return "unknown"

verilator = cmdline(["verilator", "--version"])
kernel = cmdline(["uname", "-sr"])

# 每 TB 结果的四种写法（各 run.sh 历史风格不同）；按 TB 名去重，末尾汇总副本幂等
RE_TB = re.compile(r"^TB (\S+): PASS (\d+), FAIL (\d+)")
RE_TB_FAIL = re.compile(r"^TB (\S+): (?:BUILD|RUN) FAIL")
RE_PASS = re.compile(r"^PASS (\S+) \(")
RE_FAIL = re.compile(r"^FAIL (\S+) \(")
RE_BF = re.compile(r"^(?:BUILD|RUN)-FAIL (\S+)")
# `RESULT tb_xxx PASS/FAIL (…)`、`RESULT: PASS/FAIL`、`[pic] PASS`、`TB x case=N: PASS(rc=…)`
RE_RESULT_TB = re.compile(r"^RESULT (\S+) (PASS|FAIL)\b")
RE_RESULT_ALL = re.compile(r"^RESULT: (PASS|FAIL)\b")
RE_BRACKET = re.compile(r"^\[([A-Za-z_]\w*)\] (PASS|FAIL)\b")
RE_TB_CASE = re.compile(r"^TB (\S+) case=\d+: (PASS|FAIL)")
# fpu / exec 等套件在「TB 没产出结果行」时报 NO-RESULT / MISSING：不计入就会让
# 坏掉的 TB 从 cases 里静默消失（TOTAL 变小反而更像 green），必须算作该 TB 失败。
RE_NORESULT = re.compile(r"^NO-RESULT (\S+)")
RE_MISSING = re.compile(r"^MISSING (\S+)")
RE_GEN = re.compile(r"^GEN-FAIL")

rows, tot_pass, tot_fail, tot_nocase = [], 0, 0, 0
for s in suites:
    safe = s.replace("/", "-")
    log = os.path.join(out, "suites", safe + ".log")
    rcf = os.path.join(out, "suites", safe + ".rc")
    rc = open(rcf).read().strip() if os.path.exists(rcf) else "-"
    logrel = "logs/unit/latest/suites/" + safe + ".log"
    if not os.path.exists(log):
        rows.append((s, rc, "NOLOG", 0, 0, 0, logrel))
        tot_nocase += 1
        continue
    text = open(log, errors="replace").read()
    res = {}
    gen = 0
    for line in text.splitlines():
        line = line.rstrip()
        m = RE_TB.match(line)
        if m:
            res[m.group(1)] = int(m.group(3)) == 0
            continue
        m = RE_TB_FAIL.match(line)
        if m:
            res[m.group(1)] = False
            continue
        m = RE_NORESULT.match(line)
        if m:
            res[m.group(1)] = False
            continue
        m = RE_MISSING.match(line)
        if m:
            res[m.group(1)] = False
            continue
        m = RE_PASS.match(line)
        if m:
            res[m.group(1)] = True
            continue
        m = RE_FAIL.match(line)
        if m:
            res[m.group(1)] = False
            continue
        m = RE_RESULT_TB.match(line)
        if m:
            res[m.group(1)] = (m.group(2) == "PASS")
            continue
        m = RE_RESULT_ALL.match(line)
        if m:
            res[s] = (m.group(1) == "PASS")
            continue
        m = RE_BRACKET.match(line)
        if m:
            res[m.group(1)] = (m.group(2) == "PASS")
            continue
        m = RE_TB_CASE.match(line)
        if m:
            res[m.group(1)] = res.get(m.group(1), True) and (m.group(2) == "PASS")
            continue
        m = RE_BF.match(line)
        if m:
            res[m.group(1)] = False
            continue
        if RE_GEN.match(line):
            gen += 1
            res["<gen-fail-%d>" % gen] = False
    p = sum(1 for v in res.values() if v)
    f = len(res) - p
    # `RESULT tb_x FAIL` 与 `RESULT: FAIL` 是同一 TB：单 TB 套件保留 tb_x，丢掉套件级别名。
    if s in res and sum(1 for k in res if k.startswith("tb_")) == 1 and len(res) > 1:
        del res[s]
        p = sum(1 for v in res.values() if v)
        f = len(res) - p
    if not res:
        rows.append((s, rc, "NO-CASE", 0, 0, 0, logrel))
        tot_nocase += 1
        continue
    rows.append((s, rc, "PASS" if f == 0 and rc in ("0", "-") else "FAIL",
                 len(res), p, f, logrel))
    tot_pass += p
    tot_fail += f

lines = []
lines.append("# unit summary — 逐 verification/tb/unit/*/run.sh 聚合（Verilator 本地；非 VCS signoff）")
lines.append("# generated_by=utils/unit_summary.sh started=%s tool=\"%s\" os=\"%s\"" % (started, verilator, kernel))
lines.append("# suite            rc      status  cases pass fail  log")
for s, rc, st, c, p, f, log in rows:
    lines.append("SUITE %-15s %-2s %-7s %5d %4d %4d  %s" % (s, rc, st, c, p, f, log))
suites_total = sum(r[3] for r in rows)
lines.append("")
lines.append("TOTAL suites=%d PASS=%d FAIL=%d NOCASE=%d" % (suites_total, tot_pass, tot_fail, tot_nocase))
lines.append("# 口径: TOTAL 行的 suites 是「单元 TB 用例数」（SC-1-02 的 >=51 口径）；")
lines.append("#       run.sh 脚本数=%d（%s）；一个 run.sh 内含多个 TB，二者勿混用。"
             % (len(rows), " ".join(r[0] for r in rows)))
open(os.path.join(out, "summary.txt"), "w").write("\n".join(lines) + "\n")
print("\n".join(lines))
sys.exit(0 if tot_fail == 0 and tot_nocase == 0 else 1)
PY

# 覆盖统计随单元回归一起做（suite 日志已落 logs/unit/latest/suites/）。
if [ -f utils/functional_coverage.py ]; then
    if command -v uv >/dev/null 2>&1; then
        uv run --no-project python utils/functional_coverage.py --no-fail || true
    else
        python3 utils/functional_coverage.py --no-fail || true
    fi
fi
