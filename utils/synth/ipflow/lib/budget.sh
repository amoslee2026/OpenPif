# lib/budget.sh — ipflow 12h 预算:总量解析、分片(块级/组装/分析)、每波墙钟、
# 平台早停(块级 WNS 改善 < 0.2 ps ⇒ degraded 出 ddc)、降级回收。
# 由 ip_synth.sh source;依赖 env.sh 原语与 ip_synth.sh 的 BUDGET_MIN/BUDGET_SPLITS/
# DEGRADED(降级计数)/BLOCK_SPECS/RUN_ROWS/PLAN_ROWS/PLAN_WAVES/RC。

# ---- 预算解析与分片 ------------------------------------------------------------
ip_budget_parse(){ # argv: <spec 如 12h|720m|43200s> → BUDGET_MIN(整分钟)
  local s=${1:-12h} n=""
  case "$s" in
    *[!0-9.]*) n=${s%[A-Za-z]*} ;;
    *) n=$s ;;
  esac
  case "${s##*[0-9]}" in
    h|H) BUDGET_MIN=$(awk -v v="$n" 'BEGIN{printf "%d", v*60}') ;;
    m|M) BUDGET_MIN=$(awk -v v="$n" 'BEGIN{printf "%d", v}') ;;
    s|S) BUDGET_MIN=$(awk -v v="$n" 'BEGIN{printf "%d", v/60}') ;;
    *)   BUDGET_MIN=$(awk -v v="$n" 'BEGIN{printf "%d", v}') ;;
  esac
  case "$BUDGET_MIN" in
    ''|*[!0-9]*) log "bad --budget '$s'"; return 1 ;;
  esac
  [ "$BUDGET_MIN" -lt 1 ] && { log "bad --budget '$s'"; return 1; }
  return 0
}

# 分片:块级 60% / 组装 25% / 分析 15%(min 取整;--budget 显式覆盖默认 12h)
ip_budget_split(){
  local b=${1:-$BUDGET_MIN}
  BUDGET_BLK=$(awk -v b="$b" 'BEGIN{printf "%d", b*0.60}')
  BUDGET_ASM=$(awk -v b="$b" 'BEGIN{printf "%d", b*0.25}')
  BUDGET_ANA=$(awk -v b="$b" 'BEGIN{printf "%d", b*0.15}')
  # --timeout 与块级分片取小:超时作业按失败回收(见 ip_budget_recycle)
  if [ "$TIMEOUT_MIN" -gt "$BUDGET_BLK" ]; then
    TIMEOUT_MIN="$BUDGET_BLK"
    log "WARN: --timeout ${TIMEOUT_MIN}min > 块级分片 ${BUDGET_BLK}min ⇒ 截到分片值(bsub -W 以分片为准)"
  fi
  return 0
}

# 每波墙钟:波内单块墙 = min(块级分片, 波数×每波时长) —— 同一波内块并行,波时长即分片。
ip_budget_wave_wall(){ # argv: <wave_min> → DC_WALL(HH:MM)
  local m=${1:-$BUDGET_BLK}
  printf '%02d:%02d' $(( m / 60 )) $(( m % 60 ))
}

# 超时回收:某块无 ddc 或有 ddc 但 compile_wall_s 超片 ⇒ 标记降级(复用 dc_synth
# EFFORT=fast 的 maponly 路径思想:不再编第二遍,直接按当前 ddc 出报告并标 grade)。
# 返回 0=已标记。argv: <b> <t> <rec json> <wdir>
ip_budget_recycle(){
  local b=$1 t=$2 rec=$3 wdir=$4
  local ddc wall
  ddc=$(python3 -c 'import json,sys
r=json.loads(sys.argv[1] or "{}")
print(r.get("ddc") or "")' "$rec" 2>/dev/null)
  wall=$(python3 -c 'import json,sys
r=json.loads(sys.argv[1] or "{}")
print(r.get("compile_wall_s") or 0)' "$rec" 2>/dev/null)
  local hit=0 why=""
  if [ -z "$ddc" ] || [ ! -f "${wdir}/netlist/${ddc}" ]; then
    hit=1; why="no-ddc"
  elif [ -n "$wall" ] && [ "$wall" != "0" ] \
       && [ "$(awk -v w="$wall" -v b="$BUDGET_BLK" 'BEGIN{print (w > b*60) ? 1 : 0}')" = 1 ]; then
    hit=1; why="wall>${BUDGET_BLK}min"
  fi
  if [ "$hit" = 1 ]; then
    DEGRADED=$(( DEGRADED + 1 ))
    log "WARN: budget recycle $b ($why) ⇒ quality_grade=degraded(按现有 ddc 出报告)"
    return 0
  fi
  return 1
}

# ---- 平台早停 ------------------------------------------------------------------
# 块级过去 2h WNS 改善 < 0.2 ps ⇒ 切降级出 ddc,记判据。
# 输入:$OUT/budget_earlystop.tsv(block \t wns_prev \t wns_now \t delta_ps)
# 输出:stdout 早停块列表(每行 "block<TAB>criterion");命中块由调用方标 degraded。
ip_budget_earlystop(){
  local f=$OUT/budget_earlystop.tsv
  [ -f "$f" ] || return 0
  python3 - "$f" <<'PY'
import sys
f, out = sys.argv[1], []
for line in open(f, encoding='utf-8', errors='replace'):
    p = line.strip().split('\t')
    if len(p) < 4:
        continue
    b, prev, now, d = p[0], p[1], p[2], p[3]
    try:
        d = float(d)
    except ValueError:
        continue
    # 过去 2h 改善 < 0.2 ps(含负改善)⇒ 早停
    if d < 0.2:
        out.append('%s\tcriterion=2h_WNS_delta<0.2ps(delta_ps=%.4f, prev=%s, now=%s)'
                   % (b, d, prev, now))
print('\n'.join(out))
PY
}

# 早停判据落盘:每块 trial 完成后追加一行(块名、上轮 WNS、本轮 WNS、差值 ps)
ip_budget_earlystop_record(){ # argv: <b> <wns_prev> <wns_now>
  python3 - "$OUT/budget_earlystop.tsv" "$1" "$2" "$3" <<'PY'
import sys, os, time
f, b, prev, now = sys.argv[1:5]
def fl(x):
    try: return float(x)
    except Exception: return None
pv, nw, d = fl(prev), fl(now), None
if pv is not None and nw is not None:
    d = (nw - pv) * 1000.0   # ns → ps
line = '\t'.join([b, str(prev), str(now), ('%.6f' % d if d is not None else 'na')]) + '\n'
os.makedirs(os.path.dirname(f), exist_ok=True)
with open(f, 'a', encoding='utf-8') as fh:
    fh.write(line)
PY
}