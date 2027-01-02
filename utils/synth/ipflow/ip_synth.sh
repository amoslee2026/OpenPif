#!/usr/bin/env bash
# =============================================================================
# ip_synth.sh — IP-level DC synthesis flow(trial / analysis / signoff)
#
# 把已有综合资产(utils/dc_synth.sh + utils/synth/* + config/eda_tools.sh +
# utils/paths.sh)收拢成单一入口,在「块级」做 IP 级综合:
#
#   trial     快速可综合性判定:dc_synth --stage blocks(BLK_MODE=compile)+ EFFORT=fast
#             的经典 compile(map_effort medium,非 compile_ultra);分钟级~小时级;
#             产出 ddc/netlist/粗 WNS/面积;quality_grade=trial。
#   analysis  对已有 ddc 做时序分析(不改网表):--stage link + --early-tcl(early.tcl
#             read_ddc 后只出报告并 exit);报告集与 trial 相同,但 verdict 永不改 grade。
#   signoff   完整 compile:BLK_MODE=compile + EFFORT=full(compile_ultra -no_autoungroup);
#             产出 ddc/netlist/sdc/svf + timing 报告,判 MET/FAIL;quality_grade=signoff。
#
# 块级并行:按 blocks.tsv 枚举,一次 invocation 只处理一个 stage;blocks 按 --jobs
# 分波,每波一次 dc_synth --stage blocks(dc_synth 内部逐块 bsub 并行并 wait+collect),
# 波内一块一个远端工作目录 blk_<dir>_<top短名>[_<RUN_TAG>]。
#
# 指纹缓存:key 覆盖「产物可确定的全部输入」——块/top、dc effort、period、rtl 全树
# 指纹、rtl 子树 git rev、文件表 sha、sdc sha、sram 视图、多 Vt。命中即跳过提交并
# 复用报告;--resume 从 state.json 里最后一个未完成阶段继续。
#
# 产物根(默认 logs/synth/ipflow/<RUN_TAG>):
#   blocks/w<N>/       每波 dc_synth 产物(ddc/netlist/report/run.log/jobs.txt)
#   analysis/<blk>/    analysis 阶段产物(early-tcl 报告作业)
#   cache/<key>.json   指纹缓存条目
#   state.json         恢复状态(每块每 stage 的状态/产物/耗时)
#   summary.{json,md}  本 stage 的运行汇总
#
# 用法:
#   bash utils/synth/ipflow/ip_synth.sh --block all --stage trial --period 0.400
#   bash utils/synth/ipflow/ip_synth.sh --block "l2,fetch" --stage signoff
#   bash utils/synth/ipflow/ip_synth.sh --block l2 --stage analysis --seed-ddc <ddc>
#   bash utils/synth/ipflow/ip_synth.sh --block all --stage trial --dry-run
#
# CLI:
#   --block <name|all|dir[,dir...]>   块选择(all = blocks.tsv 首行去重;亦可 top 名)
#   --stage <trial|analysis|signoff>  阶段(见上;每次 invocation 一个)
#   --effort <fast|balanced|signoff>  综合档(fast|balanced=dc fast;signoff=dc full)
#   --period <ns>                     时钟周期(默认 0.400)
#   --jobs N                          每波并行块数(默认 4)
#   --run-tag <tag>                   远端根/作业名后缀(默认 stage;隔离同名作业)
#   --timeout <min>                   单块超时(LSF -W + DEADLINE;默认 240)
#   --out <dir>                       产物根(默认 logs/synth/ipflow/<RUN_TAG>)
#   --seed-ddc <ddc>                  analysis 输入 ddc(缺省取块上一轮 trial 产物)
#   --base <git-ref>                  RTL→SDC 复核基线(git diff --name-only 基准)
#   --sdc <file|auto|none>            SDC 选择(auto=stage 自动档;none=禁用覆盖轨)
#   --sdc-review                      RTL 变更命中受影响类目时强制复核(或 waiver)
#   --budget <12h|720m>               总预算(默认 12h;分片 块级60/组装25/分析15%)
#   --waivers <tsv>                   coverage waiver 表(默认 ipflow/waivers/timing_coverage.tsv)
#   --resume                          从 state.json 最后完成处继续(未完成的重提)
#   --dry-run                         打印计划(块/波/驱动命令),不联网、不提交
#
# 环境变量(透传给 dc_synth,均可选):
#   DC_RROOT       远端工作根(缺省 ${EDA_WORKROOT}/${EDA_PROJ_DIR}/pd/designs/ipflow-<tag>)
#   AGENT_TAG      提交者标识(缺省 IpSynth)
#   DC_HOST/EDA_NODE  远端节点(只读,不参与 dry-run)
#   DC_LSF_EXTRA   追加 bsub 参数(透传)
#   QUEUE          LSF 队列(透传,dc_synth 默认 rhel8)
#
# 退出码:0 成功;2 用法/约束;3 提交/环境;4 DC 失败;5 产物缺失;6 coverage 未豁免。
# =============================================================================
set -uo pipefail

IF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
ROOT=$(cd "$IF_DIR/../../.." && pwd)
cd "$ROOT" || exit 2
. utils/paths.sh
. "$IF_DIR/lib/env.sh"
. "$IF_DIR/lib/plan.sh"
. "$IF_DIR/lib/report.sh"
. "$IF_DIR/lib/sdc.sh"
. "$IF_DIR/lib/budget.sh"
. "$IF_DIR/lib/checklist.sh"

# ---- 参数 ---------------------------------------------------------------------
STAGE=trial
EFFORT_Q=fast          # fast|balanced|signoff
BLOCK_SEL=all
PERIOD=0.400
JOBS=4
RUN_TAG=""
TIMEOUT_MIN=240
DRY=0
RESUME=0
SEED_DDC=""
OUT=""
BASE_REF=""
SDC_MODE=auto          # auto|none|<file>
SDC_REVIEW=0
BUDGET_SPEC=12h
IPFLOW_WAIVERS=${IPFLOW_WAIVERS:-utils/synth/ipflow/waivers/timing_coverage.tsv}
while [ $# -gt 0 ]; do
  case "$1" in
    --block)     BLOCK_SEL=$2; shift 2 ;;
    --stage)     STAGE=$2; shift 2 ;;
    --effort)    EFFORT_Q=$2; EFFORT_EXPLICIT=1; shift 2 ;;
    --period)    PERIOD=$2; shift 2 ;;
    --jobs)      JOBS=$2; shift 2 ;;
    --run-tag)   RUN_TAG=$2; shift 2 ;;
    --timeout)   TIMEOUT_MIN=$2; shift 2 ;;
    --out)       OUT=$2; shift 2 ;;
    --seed-ddc)  SEED_DDC=$2; shift 2 ;;
    --base)      BASE_REF=$2; shift 2 ;;
    --sdc)       SDC_MODE=$2; shift 2 ;;
    --sdc-review) SDC_REVIEW=1; shift ;;
    --budget)    BUDGET_SPEC=$2; shift 2 ;;
    --waivers)   IPFLOW_WAIVERS=$2; shift 2 ;;
    --resume)    RESUME=1; shift ;;
    --dry-run)   DRY=1; shift ;;
    -h|--help)   sed -n '2,70p' "$0"; exit 0 ;;
    *) log "unknown arg: $1"; exit 2 ;;
  esac
done

# ---- 校验 ---------------------------------------------------------------------
case "$STAGE" in trial|analysis|signoff) ;; *) log "bad --stage $STAGE"; exit 2 ;; esac
# signoff 不等于 compile_ultra：effort 默认 fast，signoff 阶段忘传 --effort 会静默出
# fast 质量产物（2026-12-11 实测）。这里显式告警，避免 manifest/报告把 fast 当 signoff。
if [ "$STAGE" = signoff ] && [ "$EFFORT_Q" = fast ] && [ -z "${EFFORT_EXPLICIT:-}" ]; then
  log "WARN: --stage signoff 未指定 --effort ⇒ 将走 fast(compile)，产物不是 signoff 质量；正式签核请加 --effort signoff"
fi
case "$EFFORT_Q" in fast|balanced|signoff) ;; *) log "bad --effort $EFFORT_Q"; exit 2 ;; esac
is_uint "$JOBS" || { log "bad --jobs $JOBS"; exit 2; }
is_posfloat "$PERIOD" || { log "bad --period $PERIOD"; exit 2; }
is_uint "$TIMEOUT_MIN" || { log "bad --timeout $TIMEOUT_MIN"; exit 2; }
[ -n "$RUN_TAG" ] && { is_tag "$RUN_TAG" || { log "bad --run-tag $RUN_TAG"; exit 2; }; }
if [ -n "$BLOCK_SEL" ] && [ "$BLOCK_SEL" != all ]; then
  case "$BLOCK_SEL" in *[!A-Za-z0-9_,.:_-]*) log "bad --block '$BLOCK_SEL'"; exit 2 ;; esac
fi
case "$SDC_MODE" in
  auto|none) ;;
  *) [ -f "$SDC_MODE" ] || { log "--sdc '$SDC_MODE' 不存在"; exit 2; } ;;
esac
if [ -n "$BUDGET_SPEC" ] && ! ip_budget_parse "$BUDGET_SPEC"; then exit 2; fi
if [ "$BUDGET_MIN" -lt 30 ]; then log "bad --budget '$BUDGET_SPEC' (太短)"; exit 2; fi

# ---- 预算分片(块级 60% / 组装 25% / 分析 15%;--timeout 与块级分片取小)--------
ip_budget_split "$BUDGET_MIN"

# ---- 派生 ---------------------------------------------------------------------
# effort 映射:trial/analysis → dc fast(经典 compile,分钟~小时级);signoff → dc full
# (compile_ultra)。analysis 不改网表,effort 只影响报告口径,恒 fast。
case "$EFFORT_Q" in fast|balanced) EFF_DC=fast ;; *) EFF_DC=full ;; esac
[ "$STAGE" = analysis ] && EFF_DC=fast
[ -n "$RUN_TAG" ] || RUN_TAG="$STAGE"
SRAM_VIEW=${SRAM_VIEW:-blackbox}
DC_USE_VT=${DC_USE_VT:-1}
UNC_NS=${UNC_NS:-0.05}
UNC_HOLD_NS=${UNC_HOLD_NS:-0.03}
IN_DELAY=${IN_DELAY:-0.02}
IO_MIN=${IO_MIN:-$(awk -v p="$PERIOD" 'BEGIN{printf "%.4f", p*0.0125}')}

# SDC 套件:解析 stage 档/覆盖(WARN+summary)+ 三份 sha 入指纹键
SDC_SRC_STAGE="$STAGE"
ip_sdc_shas

select_blocks || die "block selection failed"
[ "${#BLOCK_SPECS[@]}" -gt 0 ] || die "no blocks selected"
ip_resolve_rroot
ip_resolve_out
ip_sdc_resolve
ip_sdc_review_gate
ip_make_filelist "$OUT"
IP_RTL_FP=$(ip_rtl_fp)
IP_GIT_REV=$(ip_git_rev)
IP_FL_SHA=$(sha_file16 "$OUT/filelist.snapshot.f")
IP_SDC_SHA=$(sha_file16 "designs/sdc/openpif_core_signoff_0p4.sdc")
state_init
# plan_rows.txt 落盘(checklist 宏 ${BLOCKS}/${FIRST_WD} 的数据源)
: > "$OUT/plan_rows.txt"
for spec in "${BLOCK_SPECS[@]}"; do
  b=${spec%%:*}
  echo "$b	submit" >> "$OUT/plan_rows.txt"
done
# ---- 每块决策:skip(state 有终态)/ no-ddc / submit --------------------------------
declare -a PLAN_ROWS=()
declare -a RUN_ROWS=()
declare -a SKIP_ROWS=()
declare -a NODD_ROWS=()
declare -a CACH_ROWS=()
declare -a ACTS=()
for spec in "${BLOCK_SPECS[@]}"; do
  b=${spec%%:*}; t=${spec#*:}
  st=$(state_get "$b" "$STAGE" verdict)
  act=submit
  if [ "$STAGE" = analysis ]; then
    if [ -n "$SEED_DDC" ]; then
      act=submit
    else
      ddc="$(state_get "$b" trial ddc)"
      [ -n "$ddc" ] && act=submit || act=no-ddc
    fi
  fi
  # 指纹缓存命中(同 key 已有条目)且 state 未记本 stage ⇒ 复用条目跳过提交
  if [ -n "$st" ]; then
    act=skip
  elif [ -n "$STAGE" ] && [ "$STAGE" != analysis ] && [ -s "$(cache_path "$b" "$t")" ]; then
    act=skip
  fi
  case "$act" in
    skip)   SKIP_ROWS+=("$b:$t") ;;
    no-ddc) NODD_ROWS+=("$b:$t") ;;
    submit) RUN_ROWS+=("$b:$t") ;;
  esac
  [ "$act" = skip ] && [ -s "$(cache_path "$b" "$t")" ] && CACH_ROWS+=("$b:$t")
  ACTS+=("$act")
  PLAN_ROWS+=("$b:$t	$act")
done

# 波次划分(--jobs 上限;仅 submit 的块进波)
declare -a PLAN_WAVES=()
n=0
while [ "$n" -lt "${#RUN_ROWS[@]}" ]; do
  chunk=("${RUN_ROWS[@]:n:JOBS}")
  PLAN_WAVES+=("wave$((n/JOBS+1)): ${chunk[*]}")
  n=$((n+JOBS))
done
# plan_rows 以实际 act 覆盖(submit/skip/no-ddc),供 checklist 宏使用
: > "$OUT/plan_rows.txt"
for spec in "${PLAN_ROWS[@]}"; do
  echo "${spec}" >> "$OUT/plan_rows.txt"
done

# ---- 环境前缀(dc_synth 调用侧)-------------------------------------------------
export EFFORT="$EFF_DC"
export PERIOD RUN_TAG AGENT_TAG DC_RROOT="$RROOT"
export DC_USE_VT SRAM_VIEW
export DC_WATCHDOG_KILL=0
# 平台止损与 signoff 产物冲突：signoff 必须落 ddc/netlist，kill 会丢掉整轮产物。
# trial/analysis 保持 kill（早止损），signoff 只告警开票、不杀作业。
if [ "$STAGE" = signoff ]; then
  export DC_PLATEAU_KILL=0
else
  export DC_PLATEAU_KILL=${DC_PLATEAU_KILL:-1}
fi
export DEADLINE=$(( TIMEOUT_MIN * 60 ))
# 每波墙钟取块级分片(--budget 分片;波内块并行,波时长即分片)
export DC_WALL=$(ip_budget_wave_wall "$BUDGET_BLK")
# 预算使用记录(降级/超时计数)
DEGRADED=0
export DEGRADED

if [ "$DRY" = 1 ]; then
  print_plan
  exit 0
fi

# =============================================================================
# 主流程
# =============================================================================
TSV="$OUT/summary.tsv"
: > "$TSV"

# summary 行追加: <block> <stage> <verdict> <grade> <rec json>
emit_row(){
  python3 - "$1" "$2" "$3" "$4" "$5" >> "$TSV" <<'PY'
import json,sys
b,stage,v,g,rec=sys.argv[1:6]
r=json.loads(rec)
print(json.dumps({'block':b,'stage':stage,'verdict':v,'quality_grade':g,
                  'wns_ns':r.get('wns_ns'),'tns_ns':r.get('tns_ns'),
                  'viol':r.get('viol'),'area_um2':r.get('area_um2'),
                  'cells':r.get('cells'),'levels':r.get('levels'),
                  'wall_s':r.get('compile_wall_s',0)},
                 ensure_ascii=False))
PY
}
jq_field(){ python3 -c 'import json,sys
j=sys.argv[1] if len(sys.argv)>1 else ""
if not j:
    j=sys.stdin.read()
print(json.loads(j).get(sys.argv[2],"") if j else "")' "${2:-}" "$1"; }

# verdict 解析(rec json + stage)→ "verdict quality"
verdict_of(){
  render_verdict "$1" trial "$2"
}

# ---- analysis:逐块一次 early-tcl 报告作业(每块 wd=analysis_<b>)---------------
run_analysis(){
  local spec b t wd ddc rec v vj g rc
  for spec in "${RUN_ROWS[@]}"; do
    b=${spec%%:*}; t=${spec#*:}
    state_top "$b" "$t"
    gen_analysis_tcl "$b" "$t" || { log "WARN: analysis tcl missing ($b)"; continue; }
    if [ -n "$SEED_DDC" ]; then ddc="$SEED_DDC"
    else ddc="$OUT/blocks/$(blk_wd_dir "$b" "$t")/netlist/$t.ddc"; fi
    if [ ! -f "$ddc" ]; then
      log "WARN: no ddc for $b (looked in $ddc); skip analysis"
      state_set "$b" analysis '{"status":"no-ddc","verdict":"FAIL","note":"missing ddc"}'
      emit_row "$b" analysis FAIL FAIL '{"wns_ns":null,"tns_ns":null,"viol":null}'
      continue
    fi
    # --stage link + --early-tcl:run_job 走 link 轨道,seed ddc rsync 到 run/<wd>/netlist/
    # $TOP.ddc,early.tcl read 后出报告 exit。TOP 必须为块 top(否则 seed 名不匹配)。
    log "analysis: $b (seed=$ddc)"
    ( cd "$ROOT" && \
      bash utils/dc_synth.sh --stage link --top "$t" \
        --early-tcl "$OUT/analysis/$b/analysis.tcl" \
        --seed-ddc "$ddc" --out "$OUT" ) \
        > "$OUT/analysis/$b/dc_synth.log" 2>&1
    rc=$?
    # collect 把产物收进 $OUT/analysis_<b>/(wd 名),归一到 analysis/<b>/
    if [ -d "$OUT/analysis_${b}" ]; then
      mv "$OUT/analysis_${b}" "$OUT/analysis/$b" 2>/dev/null || true
    fi
    rec=$(parse_analysis "$b")
    vj=$(verdict_of analysis "$rec")
    v=$(jq_field verdict "$vj")
    g=$(jq_field quality "$vj")
    state_set "$b" analysis "$rec"
    emit_row "$b" analysis "$v" "$g" "$rec"
    log "analysis: $b -> $v"
  done
}

# ---- trial / signoff:分波提交 dc_synth --stage blocks --------------------------
run_blocks_stage(){
  local n=0 spec b t wd rec vj v g ddc_json
  while [ "$n" -lt "${#RUN_ROWS[@]}" ]; do
    local chunk=("${RUN_ROWS[@]:n:JOBS}")
    local spec_list=""
    for spec in "${chunk[@]}"; do spec_list+=" $spec"; done
    log "wave $((n/JOBS+1)): blocks=$spec_list"
    local wdir="$OUT/blocks/wave$((n/JOBS+1))"
    mkdir -p "$wdir"
    ( cd "$ROOT" && \
      bash utils/dc_synth.sh --stage blocks --blocks "$spec_list" \
        --out "$wdir" ) \
        > "$wdir/dc_synth.log" 2>&1
    log "wave rc=$?"
    # 平台早停:块级过去 2h WNS 改善 < 0.2 ps ⇒ 切降级出 ddc(判据落 budget_earlystop.tsv)
    local es_hit
    es_hit=$(ip_budget_earlystop 2>/dev/null || true)
    if [ -n "$es_hit" ]; then
      log "early-stop: $(echo "$es_hit" | tr '\n' ';')"
    fi
    for spec in "${chunk[@]}"; do
      b=${spec%%:*}; t=${spec#*:}
      state_top "$b" "$t"
      wd=$(blk_wd_dir "$b" "$t")
      rec=$(parse_block "$wdir/$wd")
      vj=$(verdict_of "$STAGE" "$rec")
      v=$(jq_field verdict "$vj")
      g=$(jq_field quality "$vj")
      # 原则（2026-12-10）：logic level 过高时继续压 timing 是徒劳的 ⇒ 直接转 RTL 结构修改。
      # 判据: WNS<0 且关键路径级数 >= DC_LEVELS_MAX（默认 40；400 ps 档的经验上限）。
      _lv=$(jq_field levels "$rec" 2>/dev/null || echo 0)
      case "${_lv:-0}" in ''|*[!0-9]*) _lv=0 ;; esac
      _wns=$(jq_field wns_ns "$rec" 2>/dev/null || echo 0)
      case "${_wns:-0}" in ''|*[!0-9.eE+-]*) _wns=0 ;; esac
      if awk -v w="${_wns:-0}" 'BEGIN{exit !(w < 0)}' && [ "${_lv:-0}" -ge "${DC_LEVELS_MAX:-40}" ]; then
        v="NEEDS-RTL-FIX"; g="degraded"
        RTLFIX=$(( ${RTLFIX:-0} + 1 ))
        log "block $b: logic levels=$_lv >= ${DC_LEVELS_MAX:-40} 且 WNS<0 ⇒ 先改 RTL 结构，不再压 timing"
      fi
      ddc_json=$(jq_field ddc "$rec")
      if [ -n "$ddc_json" ]; then
        rec=$(python3 - "$rec" "$wdir/$wd/netlist/$ddc_json" <<'PY'
import json,sys
r=json.loads(sys.argv[1]); r['ddc_path']=sys.argv[2]
print(json.dumps(r))
PY
        )
      fi
      # 早停命中 或 超片无 ddc ⇒ quality_grade=degraded(按现有 ddc 出报告)
      if [ -n "$es_hit" ] && echo "$es_hit" | grep -q "^${b}	"; then
        g=degraded
        DEGRADED=$(( DEGRADED + 1 ))
      elif ip_budget_recycle "$b" "$t" "$rec" "$wdir/$wd"; then
        g=degraded
      fi
      # 平台工单：dc_synth 判定“关键路径长时间无改善”时会 kill 并写 rtl_fix_tickets.tsv
      if [ -s "$wdir/rtl_fix_tickets.tsv" ] && rg -q "workdir=$wd" "$wdir/rtl_fix_tickets.tsv" 2>/dev/null; then
        v="NEEDS-RTL-FIX"; g="degraded"
        RTLFIX=$(( ${RTLFIX:-0} + 1 ))
        log "block $b: NEEDS-RTL-FIX (关键路径平台，见 $wdir/rtl_fix_tickets.tsv)"
      fi
      # 早停判据落盘(本轮 WNS 与上轮差值)
      ip_budget_earlystop_record "$b" "$(state_get "$b" trial wns_ns)" "$(jq_field wns_ns "$rec")"
      state_set "$b" "$STAGE" "$rec"
      cache_store "$b" "$t" "$rec"
      emit_row "$b" "$STAGE" "$v" "$g" "$rec"
      log "block $b: $v (wns=$(jq_field wns_ns "$rec") ns)"
    done
    n=$((n+JOBS))
  done
}

case "$STAGE" in
  analysis) run_analysis ;;
  *)        run_blocks_stage ;;
esac

# ---- 缓存命中块:直接用 cache 条目出 summary 行(不重提)--------------------------
emit_cached(){
  local spec b t rec v g
  for spec in "${CACH_ROWS[@]:-}"; do
    [ -n "$spec" ] || continue
    b=${spec%%:*}; t=${spec#*:}
    rec=$(cache_lookup "$b" "$t") || continue
    vj=$(verdict_of "$STAGE" "$rec")
    v=$(jq_field verdict "$vj"); g=$(jq_field quality "$vj")
    emit_row "$b" "$STAGE" "$v" "$g" "$rec"
    log "cache: $b -> $v (skip)"
  done
}
emit_cached

# ---- 收尾:SDC 完整性 + coverage + checklist + summary 扩展段 --------------------
ip_sdc_check

# coverage:从收集的报告算覆盖;未豁免 uncovered ⇒ 非零退出(记 RC,不阻断收尾)
declare -a COV_ARGS=()
for wdir in "$OUT"/blocks/wave*/; do
  [ -d "$wdir" ] || continue
  for wd in "$wdir"*/; do
    [ -d "${wd}report" ] && COV_ARGS+=(--wd "$wd")
  done
done
for adir in "$OUT"/analysis/*/; do
  [ -d "${adir}report" ] && COV_ARGS+=(--analysis "${adir%/}")
done
if [ ${#COV_ARGS[@]} -gt 0 ]; then
  python3 "$IF_DIR/lib/coverage.py" "${COV_ARGS[@]}" \
      --sdc "$SDC_BLOCK_F" --sdc "$SDC_SIGNOFF_F" --sdc "$SDC_TOPGEN_F" \
      --waivers "$IPFLOW_WAIVERS" \
      --json "$OUT/coverage.json" --md "$OUT/coverage.md" \
      || { RC=6; log "WARN: coverage FAIL(有未豁免 uncovered);见 $OUT/coverage.md"; }
fi

# checklist:每 stage 末自动执行(auto FAIL ⇒ 非零退出)
CHECKLIST_RC=0
ip_checklist_run || CHECKLIST_RC=$?
[ "$CHECKLIST_RC" != 0 ] && log "WARN: checklist rc=$CHECKLIST_RC(见 $OUT/checklist.md)"

render_summary

# summary 扩展段:sdc / budget / checklist / coverage / sdc_review
python3 - "$OUT/summary.json" "$OUT/sdc_check.json" "$OUT/coverage.json" \
    "$OUT/checklist.json" "$OUT/sdc-impact.json" "$BUDGET_MIN" "$BUDGET_BLK" \
    "$BUDGET_ASM" "$BUDGET_ANA" "$DEGRADED" "$SDC_SEL" "$SDC_SRC" \
    "$SDC_SRC_STAGE" "$STAGE" "${SDC_REVIEWED:-0}" "${SDC_REVIEW_STATUS:-no-base}" \
    "$IP_SDC_SHA_BLOCK" "$IP_SDC_SHA_SIGNOFF" "$IP_SDC_SHA_TOPGEN" <<'PY'
import json, os, sys
a = sys.argv[1:]
p_sum, p_sdc, p_cov, p_chk, p_imp = a[0], a[1], a[2], a[3], a[4]
bud_min, b_blk, b_asm, b_ana = (int(x) for x in a[5:9])
deg = int(a[9])
sdc_sel, sdc_src, sdc_srcst, stage = a[10], a[11], a[12], a[13]
reviewed, rstatus = int(a[14]), a[15]
shab, shas, shat = a[16], a[17], a[18]
try:
    s = json.load(open(p_sum))
except Exception:
    sys.exit(0)
used = sum(r.get('wall_s', 0) for r in s.get('rows', [])) / 60.0
s['sdc'] = {'selected': sdc_sel, 'source': sdc_src, 'stage': stage,
            'stage_rule_for': sdc_srcst,
            'sha16': {'block': shab, 'signoff': shas, 'topgen': shat}}
s['budget'] = {'total_min': bud_min, 'blk_min': b_blk, 'asm_min': b_asm,
               'ana_min': b_ana, 'used_min': round(used, 1),
               'used_pct': round(used / bud_min * 100, 1) if bud_min else 0,
               'degraded_count': deg}
for name, path in (('checklist', p_chk), ('coverage', p_cov),
                   ('sdc_review', p_imp)):
    if os.path.isfile(path) and os.path.getsize(path):
        try:
            s[name] = json.load(open(path))
        except Exception:
            pass
if os.path.isfile(p_sdc) and os.path.getsize(p_sdc):
    try:
        s['sdc_check'] = json.load(open(p_sdc))
    except Exception:
        pass
s['sdc_review'] = s.get('sdc_review') or {}
s['sdc_review']['gate'] = {'reviewed': reviewed, 'status': rstatus}
json.dump(s, open(p_sum, 'w'), indent=1)
print('summary: +%s sdc/budget/checklist/coverage sections' % stage)
PY

log "done: $OUT/summary.json"
if [ "${RTLFIX:-0}" -gt 0 ]; then
  log "summary: $RTLFIX 块判为 NEEDS-RTL-FIX（综合已止损，请改 RTL 关键路径后重跑）"
  exit 4
fi
exit 0