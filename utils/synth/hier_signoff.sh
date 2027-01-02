#!/usr/bin/env bash
# =============================================================================
# hier_signoff.sh — 全核层次化 signoff 流水线（块级 compile → 顶层 glue → 汇编 → PT STA）
#
# 为什么存在：flat 全核 `compile_ultra` 在共享集群上 12 h+ 只拿到 ~1 核、仍停在
# mapping（无 netlist/timing/area）。分层把「3 M cell 一次映射」拆成「N 块并行 +
# 顶层只编 glue」，任一阶段失败都能定位到块。
#
# 阶段（各自可单独重跑；产物都在 $OUTBASE 下）：
#   blocks    每块一次 `dc_synth.sh --stage blocks`（I/O 0.02 ns、多 Vt、compile_ultra）
#   glue      顶层 compile：块 set_dont_touch，只编 glue；删块 design 后写 glue 网表
#   assemble  glue.v + 各块 <top>.syn.v（模块改名对齐 mangle 名）→ openpif_core_top.hier.v
#   sta       PrimeTime 读 hier.v + 顶层 400 ps SDC，报 WNS/TNS/viol/levels/分组
#   all       blocks（远端已有则跳过）→ glue → assemble → sta
#
# 为什么不在 DC 里 read_ddc 绑块（VERIFIED 2026-12-07，hierbind 605427/605550）：
#   参数化块 link 报 LINK-17（design 参数表与实例要求不一致 ⇒ 分家，实例仍绑 RTL 版）；
#   普通名块 read_ddc 的副本被 WORK 里的 RTL 版遮住（UIO-92）。⇒ 改在文本层汇编。
#
# 用法：
#   bash utils/synth/hier_signoff.sh plan
#   bash utils/synth/hier_signoff.sh blocks [--blocks "dir:top ..."] [--force]
#   bash utils/synth/hier_signoff.sh glue
#   bash utils/synth/hier_signoff.sh assemble
#   bash utils/synth/hier_signoff.sh sta [--corners "tt ss"] [--netlist <v>] [--top <T>]
#   bash utils/synth/hier_signoff.sh all
#   通用：--out <dir>（默认 logs/synth/hier） --period 0.400 --io 0.02 --unc 0.05
#         --rroot <远端根> --tag <AGENT_TAG> --deadline <秒> --no-wait
#
# 规则：EDA 只在 远端节点，必须 bsub；DC 作业一律经 utils/dc_synth.sh（槽位经 utils/dc_run.sh）。
# =============================================================================
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../.." && pwd)
cd "$ROOT" || exit 2
. utils/paths.sh
log(){ printf '[hier] %s\n' "$*" >&2; }

HOST=${DC_HOST:-${EDA_NODE:-远端节点}}
QUEUE=${QUEUE:-rhel8}
TOP=openpif_core_top
PERIOD=0.400
IO=0.02
UNC=0.05
TAG=${AGENT_TAG:-HierSynth}
RROOT=${HIER_RROOT:-${EDA_WORKROOT:-$HOME/eda/<EDA_USER>}/${EDA_PROJ_DIR:?set EDA_PROJ_DIR}/pd/designs/hier}
OUTBASE=logs/synth/hier
BLKS="${HIER_BLOCK_GLOB:-$OUTBASE/blocks*}"
BLOCKS=""
FORCE=0
WAIT=1
CORNERS="tt"
NETLIST=""
EFFORT=full
STAGE=""

while [ $# -gt 0 ]; do
  case "$1" in
    blocks|collect|glue|assemble|sta|all|plan) STAGE=$1; shift ;;
    --blocks)   BLOCKS=$2; shift 2 ;;
    --blks)     BLKS=$2; shift 2 ;;
    --out)      OUTBASE=$2; shift 2 ;;
    --period)   PERIOD=$2; shift 2 ;;
    --io)       IO=$2; shift 2 ;;
    --unc)      UNC=$2; shift 2 ;;
    --rroot)    RROOT=$2; shift 2 ;;
    --tag)      TAG=$2; shift 2 ;;
    --effort)   EFFORT=$2; shift 2 ;;
    --deadline) DEADLINE=$2; shift 2 ;;
    --corners)  CORNERS=$2; shift 2 ;;
    --netlist)  NETLIST=$2; shift 2 ;;
    --top)      TOP=$2; shift 2 ;;
    --force)    FORCE=1; shift ;;
    --no-wait)  WAIT=0; shift ;;
    -h|--help)  sed -n '2,40p' "$0"; exit 0 ;;
    *)          log "unknown arg: $1"; exit 2 ;;
  esac
done
[ -n "$STAGE" ] || { log "need stage: blocks|glue|assemble|sta|all|plan"; exit 2; }
DEADLINE=${DEADLINE:-43200}
HIER_SLOTS=${HIER_SLOTS:-2}   # 本流水线可用的全局 DC 槽位数（默认 2，与 DC_SLOTS 政策一致）
BLK_FILE=synth/hier/blocks.tsv

NO_BLOCKS=${HIER_NO_BLOCKS:-0}
if [ "$BLOCKS" = "none" ]; then NO_BLOCKS=1; BLOCKS=""; fi
if [ "$NO_BLOCKS" = 1 ]; then BLOCKS=""; fi
if [ -z "$BLOCKS" ] && [ "$NO_BLOCKS" != 1 ] && [ -f "$BLK_FILE" ]; then
  BLOCKS=$(awk '!/^#/ && NF>=2 {printf "%s:%s:%s ", $1, $2, ($3 == "" ? $2 : $3)}' "$BLK_FILE")
fi
BLOCKS=$(printf '%s' "$BLOCKS" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
# 允许 --blocks 用 "dir:top" 两段式：缺的 inst 从 blocks.tsv 按 top 补齐（glue 阶段要按实例名定位）
_norm=""
for _s in $BLOCKS; do
  case "$_s" in
    *:*:*) _norm="$_norm $_s" ;;
    *:*)
      _t=${_s#*:}
      _i=$(awk -v t="$_t" '!/^#/ && $2==t {print $3; exit}' "$BLK_FILE" 2>/dev/null)
      [ -n "$_i" ] || { log "block '$_s' 缺 inst 且 blocks.tsv 里查不到（用 dir:top:inst 三段式）"; exit 2; }
      _norm="$_norm ${_s}:$_i" ;;
    *) log "bad block spec: $_s"; exit 2 ;;
  esac
done
BLOCKS=$(printf '%s' "$_norm" | sed -E 's/^[[:space:]]+//')
[ -n "$BLOCKS" ] || [ "$NO_BLOCKS" = 1 ] || { log "empty block list"; exit 2; }
blk_tops(){  for s in $BLOCKS; do printf '%s ' "$(echo "$s" | cut -d: -f2)"; done; }
blk_insts(){ for s in $BLOCKS; do printf '{%s %s} ' "$(echo "$s" | cut -d: -f2)" "$(echo "$s" | cut -d: -f3)"; done; }

gen_tcl(){ # template outfile  (替换 @TOP@ @PERIOD@ @UNC@ @UNC_HOLD@ @IO_BUDGET@ @IO_MIN@ @BUS_RATIO@ @EFFORT@ @BLOCK_TOPS@ @BLOCK_DDC@)
  local tpl=$1 out=$2 io_min
  io_min=${IO_MIN:-$(awk -v p="$PERIOD" 'BEGIN{printf "%.4f", p*0.0125}')}
  TOP="$TOP" PERIOD="$PERIOD" UNC="$UNC" UNC_HOLD="${UNC_HOLD:-0.03}" IOB="$IO" IO_MIN="$io_min" \
  HIER_EFFORT="$EFFORT" BR="${BUS_RATIO:-1}" \
  BLOCK_TOPS="$(blk_tops)" BLOCK_INSTS="$(blk_insts)" BLOCK_DDC="${BLOCK_DDC:-}" python3 - "$tpl" "$out" <<'PY'
import os, sys
tpl, out = sys.argv[1], sys.argv[2]
s = open(tpl, encoding='utf-8').read()
tops = os.environ.get('BLOCK_TOPS', '').split()
sub = {
    '@TOP@': os.environ['TOP'],
    '@PERIOD@': os.environ['PERIOD'],
    '@UNC@': os.environ['UNC'],
    '@UNC_HOLD@': os.environ['UNC_HOLD'],
    '@IO_BUDGET@': os.environ['IOB'],
    '@IO_MIN@': os.environ['IO_MIN'],
    '@BUS_RATIO@': os.environ['BR'],
    '@EFFORT@': os.environ['HIER_EFFORT'],
    '@BLOCK_TOPS@': ' '.join(tops),
    '@BLOCK_DDC@': os.environ.get('BLOCK_DDC', ''),
    '@BLOCK_INSTS@': os.environ.get('BLOCK_INSTS', ''),
}
for k, v in sub.items():
    s = s.replace(k, v)
left = [k for k in sub if k in s]
if left:
    sys.exit('unreplaced placeholders: %s' % left)
open(out, 'w', encoding='utf-8').write(s)
print('tcl -> %s (%d block tops)' % (out, len(tops)))
PY
}

# ---- blocks -----------------------------------------------------------------
stage_blocks(){
  log "blocks: $BLOCKS"
  AGENT_TAG="$TAG" DC_RROOT="$RROOT" DC_USE_VT=1 IN_DELAY="$IO" OUT_DELAY="$IO" \
  DEADLINE="$DEADLINE" PROGRESS_TIMEOUT=$(( DEADLINE / 3 )) DC_WATCHDOG_KILL=0 \
  bash utils/dc_run.sh "$TAG" --slots "${HIER_SLOTS:-2}" --timeout "$DEADLINE" -- \
    bash utils/dc_synth.sh --period "$PERIOD" --stage blocks \
         --blocks "$(for s in $BLOCKS; do printf '%s:%s ' "$(echo "$s" | cut -d: -f1)" "$(echo "$s" | cut -d: -f2)"; done)" \
         --out "$OUTBASE/blocks" || return $?
  log "blocks done"
}

# ---- collect（兜底：块作业被外部 kill 时 dc_synth 不会 collect）--------------
stage_collect(){
  local n=0 miss=""
  for s in $BLOCKS; do
    local d t w
    d=$(echo "$s" | cut -d: -f1); t=$(echo "$s" | cut -d: -f2)
    w="blk_${d}_${t#openpif_}"
    ssh "$HOST" "test -s $RROOT/run/$w/netlist/$t.syn.v" 2>/dev/null || { miss="$miss $t"; continue; }
    mkdir -p "$OUTBASE/$w/netlist" "$OUTBASE/$w/report"
    rsync -a "$HOST:$RROOT/run/$w/netlist/" "$OUTBASE/$w/netlist/" >/dev/null 2>&1
    rsync -a "$HOST:$RROOT/run/$w/report/" "$OUTBASE/$w/report/" >/dev/null 2>&1
    rsync -a "$HOST:$RROOT/run/$w/run.log" "$OUTBASE/$w/run.log" >/dev/null 2>&1
    n=$((n+1))
  done
  log "collect: $n block(s) pulled into $OUTBASE/blk_*"
  [ -z "$miss" ] || { log "collect: still missing:$miss"; return 6; }
}

# ---- glue -------------------------------------------------------------------
stage_glue(){
  local gen=logs/synth/hier-glue.tcl
  mkdir -p "$(dirname "$gen")"
  gen_tcl synth/hier/glue_only.tcl.in "$gen" || return 3
  log "full-core: compile_ultra -no_autoungroup（块清单=$(echo $BLOCKS | wc -w) 个，空=不冻结）；extra=$gen"
  AGENT_TAG="$TAG" DC_RROOT="$RROOT" DC_USE_VT=1 MEM=96000 \
  DEADLINE="$DEADLINE" PROGRESS_TIMEOUT=$(( DEADLINE / 3 )) DC_WATCHDOG_KILL=0 \
  bash utils/dc_run.sh "$TAG" --slots "${HIER_SLOTS:-2}" --timeout "$DEADLINE" -- \
    bash utils/dc_synth.sh --period "$PERIOD" --stage link \
         --out "$OUTBASE/glue" --extra-tcl "$gen"
  local rc=$?
  local gv="$OUTBASE/glue/top_link/netlist/$TOP.glue.v"
  [ -s "$gv" ] || { log "glue netlist missing: $gv"; return 5; }
  log "glue OK: $gv ($(du -h "$gv" | cut -f1))"
  return $rc
}

# ---- assemble ---------------------------------------------------------------
stage_assemble(){
  local gv="$OUTBASE/glue/top_link/netlist/$TOP.glue.v"
  local logf="$OUTBASE/glue/top_link/run.log"
  [ -s "$gv" ] || { log "glue netlist not found: $gv (run 'glue' first)"; return 5; }
  # 块在顶层实际使用的 design 名（mangle）从 glue 日志的 freeze 行取；取不到则回退同名
  # freeze 行格式：INFO-GLUE: freeze <ref> for <top> (inst <inst>)
  local freezel
  # 行格式：INFO-GLUE: freeze <ref> for <top> (inst <inst>) → $3=ref $5=top
  # 注意用 `grep -o` 而不是 `rg`：rg 只存在于 agent harness 的内建 PATH，脚本实际运行环境
  # （/usr/bin/bash、登录节点）里没有 ⇒ 旧写法 freezel 恒空，参数化块会以 plain 名拼进
  # hier 网表（glue 里是 mangle 名 + 空壳模块），PT 看到的块逻辑静默缺失。
  freezel=$(grep -oE 'INFO-GLUE: freeze [^ ]+ for [^ ]+' "$logf" 2>/dev/null | awk '{print $5":"$3}')
  log "freeze map (top:ref): $(echo $freezel | tr ' ' ';')"
  local args=() miss=""
  for s in $BLOCKS; do
    # blocks.tsv 是 dir:top:inst 三段式；`${s#*:}` 只去掉第一段 ⇒ t 变成 "top:inst"
    # （旧实现因此恒拼出 netlist/openpif_fetch_top:u_fetch_top.syn.v ⇒ assemble 恒 return 6）。
    local t f
    t=${s#*:}; t=${t%%:*}
    # 两种落盘形态都要认：dc_synth blocks 阶段的 blocks-w*/blk_<d>_<s>/，以及 collect 阶段
    # 直接摊平的 blk_<d>_<s>/
    f=$(compgen -G "$OUTBASE/blocks*/blk_*/netlist/$t.syn.v" 2>/dev/null | head -1)
    [ -n "$f" ] || f=$(compgen -G "$OUTBASE/blk_*/netlist/$t.syn.v" 2>/dev/null | head -1)
    if [ -z "$f" ]; then miss="$miss $t"; continue; fi
    local used=$t
    for kv in $freezel; do
      if [ "${kv%%:*}" = "$t" ]; then used=${kv#*:}; fi
    done
    args+=(--block "$t:$used:$f")
  done
  [ -z "$miss" ] || { log "block netlists missing:$miss（看 $BLKS）；缺块不许汇编"; return 6; }
  local out="$OUTBASE/$TOP.hier.v"
  python3 utils/synth/hier_assemble.py --glue "$gv" "${args[@]}" \
      --out "$out" --report "$OUTBASE/$(basename "$out" .v).assemble.tsv" || return $?
  log "hier netlist: $out"
}

# ---- sta --------------------------------------------------------------------
stage_sta(){
  local nl=${NETLIST:-$OUTBASE/$TOP.hier.v}
  [ -s "$nl" ] || { log "netlist not found: $nl (run 'assemble' first)"; return 5; }
  local stamp; stamp=$(date +%Y%m%dT%H%M%S)
  local rd="$RROOT/sta-$stamp"
  log "sta: $nl corners=[$CORNERS] remote=$rd"
  local sdc_sign=designs/sdc/openpif_core_signoff_0p4.sdc
  local sdc_topg=synth/openpif_core_top/generate_sdc/openpif_core_top.sdc
  [ -f "$sdc_sign" ] || { log "signoff SDC missing: $sdc_sign"; return 3; }
  [ -f "$sdc_topg" ] || { log "top generated SDC missing: $sdc_topg"; return 3; }
  local sdc_sign_sha sdc_topg_sha nl_sha nl_rel
  sdc_sign_sha=$(sha256sum "$sdc_sign" | awk '{print $1}')
  sdc_topg_sha=$(sha256sum "$sdc_topg" | awk '{print $1}')
  nl_sha=$(sha256sum "$nl" | awk '{print $1}')
  nl_rel=$(realpath -m --relative-to="$ROOT" "$nl" 2>/dev/null || echo "$nl")
  case "$nl_rel" in ..|../*|/*) nl_rel=$nl ;; esac
  ssh "$HOST" "mkdir -p '$rd/netlist' '$rd/constraints' '$rd/run'" || return 3
  for c in $CORNERS; do ssh "$HOST" "mkdir -p '$rd/report/$c'"; done
  rsync -a "$nl" "$HOST:$rd/netlist/$(basename "$nl")" || return 3
  rsync -a "$sdc_topg" "$HOST:$rd/constraints/" || return 3
  # 转接层只 source 签核本体 ⇒ 本体必须同目录（2026-12-08 改为单一事实源）
  rsync -a "$sdc_sign" "$HOST:$rd/constraints/" || return 3
  # P0-3：提交 PT 前校验远端两份 SDC 的完整 SHA-256 与本地一致。
  local rsign rtopg
  rsign=$(ssh "$HOST" "sha256sum '$rd/constraints/openpif_core_signoff_0p4.sdc' 2>/dev/null | awk '{print \$1}'" 2>/dev/null || true)
  rtopg=$(ssh "$HOST" "sha256sum '$rd/constraints/openpif_core_top.sdc' 2>/dev/null | awk '{print \$1}'" 2>/dev/null || true)
  [ "$rsign" = "$sdc_sign_sha" ] || { log "remote signoff SDC sha mismatch: local=$sdc_sign_sha remote=${rsign:-<missing>}"; return 3; }
  [ "$rtopg" = "$sdc_topg_sha" ] || { log "remote top SDC sha mismatch: local=$sdc_topg_sha remote=${rtopg:-<missing>}"; return 3; }
  rsync -a utils/sta/n6_corners.tcl synth/hier/pt_hier_sta.tcl "$HOST:$rd/" || return 3
  mkdir -p "$OUTBASE/sta-$stamp"
  python3 - "$OUTBASE/sta-$stamp/provenance.json" "$TOP" "$nl" "$nl_rel" "$nl_sha" \
           "$sdc_sign" "$sdc_sign_sha" "$sdc_topg" "$sdc_topg_sha" \
           "$CORNERS" "$HOST" "$rd" <<'PY'
import json, sys, time
(out, top, nl, nl_rel, nl_sha, sdc_sign, sdc_sign_sha,
 sdc_topg, sdc_topg_sha, corners, host, rd) = sys.argv[1:13]
json.dump({
    "script": "utils/synth/hier_signoff.sh",
    "top": top,
    "netlist": nl,
    "netlist_relative": nl_rel,
    "netlist_sha256": nl_sha,
    "sdc_file": "designs/sdc/openpif_core_signoff_0p4.sdc",
    "sdc_sha256": sdc_sign_sha,
    "top_generated_sdc_file": "synth/openpif_core_top/generate_sdc/openpif_core_top.sdc",
    "top_generated_sdc_sha256": sdc_topg_sha,
    "sdc_remote_sha256_verified": True,
    "corners": corners.split(),
    "host": host,
    "remote_root": rd,
    "pt_version": "V-2023.12-SP5",
    "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
}, open(out, "w"), indent=2)
PY
  rsync -a "$OUTBASE/sta-$stamp/provenance.json" "$HOST:$rd/provenance.json" || return 3
  local nlb; nlb=$(basename "$nl")
  for c in $CORNERS; do
    local runf; runf=$(mktemp)
    {
      echo '#!/bin/bash'
      echo 'source /eda_tools/bashrc_sample >/dev/null 2>&1'
      echo 'module load prime/V-2023.12-SP5 >/dev/null 2>&1'
      echo "export PT_CORNER=$c"
      echo "export PT_TOP=$TOP"
      echo "export PT_NETLIST=netlist/$nlb"
      echo 'export PT_SDC=constraints/openpif_core_top.sdc'
      echo "mkdir -p report/$c"
      printf "%s '%s' || exit 9\n" 'cd' "$rd"
      echo "echo \"PT_PROVENANCE top=$TOP signoff_sdc=$sdc_sign signoff_sha256=$sdc_sign_sha top_sdc=$sdc_topg top_sha256=$sdc_topg_sha netlist=$nl_rel netlist_sha256=$nl_sha corner=$c\" > report/$c/pt.log"
      echo "pt_shell -f pt_hier_sta.tcl >> report/$c/pt.log 2>&1"
      echo 'echo "PT_EXIT=$?" >> report/'$c'/pt.log'
    } > "$runf"
    rsync -a "$runf" "$HOST:$rd/run/run_$c.sh" || { mv "$runf" /tmp/; return 3; }
    ssh "$HOST" "chmod +x '$rd/run/run_$c.sh'" >/dev/null 2>&1
    mv "$runf" /tmp/deleted-sta-run-$$.sh
    local jid
    jid=$(ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bsub -q $QUEUE -n ${PT_N:-8} -R 'span[hosts=1]' -R 'rusage[mem=${PT_MEM:-64000}]' -R 'order[r15s]' -J hier_pt_${c}_${stamp} -o '$rd/report/$c/lsf.out' -e '$rd/report/$c/lsf.err' '$rd/run/run_$c.sh'" 2>&1 | sed -n 's/Job <\([0-9]*\)>.*/\1/p')
    [ -n "$jid" ] || { log "bsub failed for corner $c"; return 4; }
    log "PT $c submitted: job $jid"
  done
  [ "$WAIT" = 1 ] || { log "not waiting (--no-wait)"; return 0; }
  local n_c n_max t_end
  n_c=$(echo $CORNERS | wc -w)
  # 等待上界按 --deadline（默认 12 h）算，不再是固定 480×30 s 的 4 h（P2-8）。
  n_max=$(( ${DEADLINE:-43200} / 30 )); [ "$n_max" -lt 20 ] && n_max=20
  t_end=$(( $(date +%s) + n_max * 30 ))
  local timed_out=1
  for i in $(seq 1 "$n_max"); do
    local done_n=0
    for c in $CORNERS; do
      ssh "$HOST" "grep -q PT_EXIT '$rd/report/$c/pt.log' 2>/dev/null" && done_n=$((done_n+1))
    done
    [ "$done_n" -eq "$n_c" ] && { timed_out=0; break; }
    [ "$(date +%s)" -ge "$t_end" ] && break
    sleep 30
  done
  mkdir -p "$OUTBASE/sta-$stamp"
  rsync -a "$HOST:$rd/report/" "$OUTBASE/sta-$stamp/" || return 5
  log "sta reports -> $OUTBASE/sta-$stamp"
  local pt_bad=""
  for c in $CORNERS; do
    [ -f "$OUTBASE/sta-$stamp/$c/summary.tsv" ] && { echo "== PT $c"; column -t -s $'\t' "$OUTBASE/sta-$stamp/$c/summary.tsv"; }
    grep -E '^PT_SUMMARY|^PT_GROUP' "$OUTBASE/sta-$stamp/$c/pt.log" 2>/dev/null || true
    local code; code=$(sed -n 's/^PT_EXIT=//p' "$OUTBASE/sta-$stamp/$c/pt.log" 2>/dev/null | tail -1)
    case "${code:-missing}" in
      0) ;;
      missing) pt_bad="$pt_bad $c(no_PT_EXIT)"; timed_out=1 ;;
      *) pt_bad="$pt_bad $c(rc=$code)" ;;
    esac
  done
  [ "$timed_out" = 0 ] || { log "sta: PT 未在 ${DEADLINE}s 内全部结束（超时或无限日志）"; return 4; }
  [ -z "$pt_bad" ] || { log "sta: PT 失败:$pt_bad"; return 4; }
  return 0
}

# ---- main -------------------------------------------------------------------
case "$STAGE" in
  plan)
    echo "blocks ($(echo $BLOCKS | wc -w)):"
    for s in $BLOCKS; do echo "  ${s%%:*} -> ${s#*:}"; done
    echo "rroot=$RROOT out=$OUTBASE period=$PERIOD ns io=$IO ns unc=$UNC ns tag=$TAG blks=$BLKS"
    ssh "$HOST" "du -sh $RROOT 2>/dev/null" || true ;;
  blocks)   stage_blocks   || exit $? ;;
  collect)  stage_collect  || exit $? ;;
  glue)     stage_glue     || exit $? ;;
  assemble) stage_assemble || exit $? ;;
  sta)      stage_sta      || exit $? ;;
  all)
    if [ "$FORCE" = 0 ] && { compgen -G "$OUTBASE/blocks*/blk_*/netlist/*.syn.v" >/dev/null 2>&1 \
        || compgen -G "$OUTBASE/blk_*/netlist/*.syn.v" >/dev/null 2>&1; }; then
      log "本地已有块网表（$BLKS）⇒ 跳过 blocks（--force 强制重编）"
    else
      stage_blocks || exit $?
    fi
    stage_collect  || exit $?
    stage_glue     || exit $?
    stage_assemble || exit $?
    stage_sta      || exit $? ;;
  *) log "bad stage"; exit 2 ;;
esac
log "done ($STAGE)"
