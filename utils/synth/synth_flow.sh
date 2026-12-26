#!/usr/bin/env bash
# =============================================================================
# synth_flow.sh — OPENPIF DC 综合的统一入口（blocks | top(bottom-up) | incremental | all）
#
# 把 plan/ongoing/synth_optimization_plan.md 的 E1/E2/E4 结论固化成可重跑流程：
#   blocks       每块一次 compile_ultra（多 Vt，VT=1），产物 <blk>/netlist/<top>.ddc
#   top          bottom-up：块 ddc 先 read_ddc，只编 glue（非参数化块剔除 top 源文件；
#                参数化块必须先用 utils/synth/gen_block_wrapper.py 出同参 wrapper ddc），
#                块实例 set_dont_touch + set_boundary_optimization false，link 出全核
#                （参数化块需同参 wrapper/同名 mangled ddc，否则 ELAB-343/LINK-17，见台账 E2）
#   incremental  复用已有已映射 ddc，compile_ultra -incremental（跳过 analyze/elaborate/link）
#   all          blocks → top
#
# 多 Vt（用户 2026-12-08 澄清）：是允许的时序手段，不强制。默认 DC_USE_VT=1（块级/顶层 glue），
# 可显式 DC_USE_VT=0 做 SVT A/B（顶层 flat 因 OPT-1233 崩溃时只对顶层用 SVT）。
# 每次运行把实际 DC_USE_VT 与库清单写进 dc_qor.json provenance。
#
# 用法：
#   bash utils/synth/synth_flow.sh --stage all --period 0.4 --effort full --out logs/synth/flow-x
#   bash utils/synth/synth_flow.sh --stage blocks --blocks "l2:openpif_l2_top" --reuse-ddc
#   bash utils/synth/synth_flow.sh --stage top --blocks "..." --period 0.4
#   bash utils/synth/synth_flow.sh --stage incremental --top openpif_l2_top --seed-ddc <ddc>
#
# 选项：
#   --stage all|blocks|top|incremental   (默认 all)
#   --blocks "<dir>:<top>[:<inst>] ..."  (默认读 synth/hier/blocks.tsv)
#   --top <module>                       顶层（默认 openpif_core_top）
#   --period <ns>                        时钟周期（默认 0.4）
#   --effort medium|full                 medium = classic compile(medium/low)，full = compile_ultra
#   --out <dir>                          产物根（默认 logs/synth/flow-<tag>-<ts>）
#   --tag <name>                         AGENT_TAG / 远端私有根名（默认 SynthFlow）
#   --reuse-ddc                          blocks/top 已有同口径 ddc 时跳过重编
#   --seed-ddc <file>                    incremental 的输入网表 ddc
#   --lsf-extra "<args>"                 透传 DC_LSF_EXTRA（E4 资源实验）
#   --distributed                        尝试分布式（站点能力未确认；显式失败，不静默降级）
#
# 产物：<out>/dc_qor.json（统一 WNS/TNS/viol/area/levels/wall/provenance）、
#       <out>/provenance.json、各阶段原始 run.log/report/netlist。
# 退出：0=成功；2=用法/约束；3=提交/环境；4=DC 失败；5=产物缺失；6=绑定不完整。
# =============================================================================
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../.." && pwd)
cd "$ROOT" || exit 2
. utils/paths.sh
log(){ printf '[flow] %s\n' "$*" >&2; }
die(){ log "FAIL: $*"; exit "${RC:-2}"; }

STAGE=all
TOP=openpif_core_top
PERIOD=0.400
EFFORT=medium
OUT=""
TAG=${AGENT_TAG:-SynthFlow}
BLOCKS=""
REUSE=0
SEED_DDC=""
BDDC_OVERRIDE=${BDDC_OVERRIDE:-}   # --block-ddc 映射；set -u 下必须先有初值（blk_ddc_path 无条件展开）
LSF_EXTRA_ARG=""
DISTRIBUTED=0
DRY=0
FINALIZE_ONLY=0
PHASE=compile
IO=0.02
BLOCK_TSV=synth/hier/blocks.tsv
EXCL_DIRS=""
RUN_TAG=${RUN_TAG:-}
TS=$(date +%Y%m%d-%H%M%S)

while [ $# -gt 0 ]; do
  case "$1" in
    --stage)      STAGE=$2; shift 2 ;;
    --blocks)     BLOCKS=$2; shift 2 ;;
    --top)        TOP=$2; shift 2 ;;
    --period)     PERIOD=$2; shift 2 ;;
    --effort)     EFFORT=$2; shift 2 ;;
    --out)        OUT=$2; shift 2 ;;
    --tag)        TAG=$2; shift 2 ;;
    --reuse-ddc)  REUSE=1; shift ;;
    --seed-ddc)   SEED_DDC=$2; shift 2 ;;
    --lsf-extra)  LSF_EXTRA_ARG=$2; shift 2 ;;
    --exclude-dir) EXCL_DIRS=${EXCL_DIRS:+$EXCL_DIRS,}$2; shift 2 ;;
    --io)         IO=$2; shift 2 ;;
    --sram-view)  SRAM_VIEW=$2; shift 2 ;;
    --unc)        UNC_NS=$2; shift 2 ;;
    --unc-hold)   UNC_HOLD_NS=$2; shift 2 ;;
    --block-ddc)  BDDC_OVERRIDE=${BDDC_OVERRIDE:+$BDDC_OVERRIDE,}$2; shift 2 ;;
    --distributed) DISTRIBUTED=1; shift ;;
    --dry-run)     DRY=1; shift ;;
    --run-tag)     RUN_TAG=$2; shift 2 ;;
    --finalize-only) FINALIZE_ONLY=1; shift ;;
    --bind-probe)  PHASE=probe; shift ;;
    -h|--help)    sed -n '2,45p' "$0"; exit 0 ;;
    *) log "unknown arg: $1"; exit 2 ;;
  esac
done

case "$STAGE" in all|blocks|top|incremental) ;; *) log "bad --stage $STAGE"; exit 2 ;; esac
case "$EFFORT" in medium|full) ;; *) log "--effort must be medium|full (got $EFFORT)"; exit 2 ;; esac
# SRAM 文件表视图：dc_synth 的 SRAM_VIEW 直接决定 area/WNS 语义，必须透传并进 provenance。
SRAM_VIEW=${SRAM_VIEW:-blackbox}
case "$SRAM_VIEW" in flop|blackbox) ;; *) log "--sram-view must be flop|blackbox (got $SRAM_VIEW)"; exit 2 ;; esac
export SRAM_VIEW
# setup/hold 不确定度：两档分开（签核 A 的 tt = 0.050/0.030）。IO_MIN 默认 1.25% period。
UNC_NS=${UNC_NS:-0.05}
UNC_HOLD_NS=${UNC_HOLD_NS:-0.03}
IO_MIN=${IO_MIN:-$(awk -v p="$PERIOD" 'BEGIN{printf "%.4f", p*0.0125}')}
export UNC_NS UNC_HOLD_NS IO_MIN
# P0-3：顶层 glue 实际 source 的 SDC（canonical 仓库相对路径）；不再靠 bu_top 模板里的隐式
# 默认值。run_top 显式把它同时传给 bu_tcl 渲染（@SDC_FILE@/@SDC_REL@/@SDC_SHA@）和
# dc_synth --early-sdc，使 dc_qor.provenance 与 BU_SDC 日志可交叉校验。
SDC_TOP=${SDC_TOP:-designs/sdc/openpif_core_signoff_0p4.sdc}
SDC_TOP=${SDC_TOP#../../src/}
case "$STAGE" in
  all|top) [ -f "$SDC_TOP" ] || { log "top SDC missing: $SDC_TOP"; exit 2; } ;;
esac
# canonical defines：SYNTHESIS 恒在首位且去重（与 ip_bottomup/sh dc_synth 同口径）。
DEFINES_NORM="SYNTHESIS"
for _d in ${SYN_DEFINES:-}; do
  case " $DEFINES_NORM " in
    *" $_d "*) ;;
    *) DEFINES_NORM="$DEFINES_NORM $_d" ;;
  esac
done
# 多 Vt 是「允许」的时序手段（用户 2026-12-08 澄清），不强制：默认 1，可显式 DC_USE_VT=0 做 A/B；
# 每次运行都把实际值写进 dc_qor.json provenance（顶层 flat 因 OPT-1233 崩溃时可只对顶层用 SVT）。
DC_USE_VT=${DC_USE_VT:-1}
case "$DC_USE_VT" in 0|1) ;; *) log "DC_USE_VT must be 0|1 (got $DC_USE_VT)"; exit 2 ;; esac
export DC_USE_VT
if [ "$DRY" = 1 ]; then
  log "dry-run: 只生成 tcl/文件表，不提交 bsub（绝不占槽）"
  export DC_DRY=1
fi
if [ "$DISTRIBUTED" = 1 ]; then
  # 站点结论：dc_shell 的 set_host_options -name 需要 DC NXT license（UIO-310）；
  # dcnxt_shell 接受 -name "dpx_host_options" 但 start_dpx 未在脚本可用面暴露。
  # 这里不静默降级：要跑分布式必须先确认 feature + worker host，见 E5 实验记录。
  log "REFUSE: --distributed 未在本站点验证（见 plan ledger E5）；不带该开关重跑。"
  exit 2
fi

OUT=${OUT:-logs/synth/flow-${TAG}-$TS}
OUT=$(qy_path "$OUT" "logs/synth/flow-${TAG}-$TS") || die "invalid --out"
mkdir -p "$OUT"
RROOT=${DC_RROOT:-${EDA_WORKROOT:-$HOME/eda/<EDA_USER>}/${EDA_PROJ_DIR:?set EDA_PROJ_DIR}/pd/designs/sf-${TAG}}
# EFFORT 内部口径：dc_synth 只有 full|fast|low；medium 映射到 classic compile(medium/low)。
DC_EFFORT=$EFFORT
[ "$EFFORT" = medium ] && DC_EFFORT=fast
GEN_EXCLUDE=""
GEN_EXCLUDE_FILES=""
declare -a BSPEC=()
declare -a BDIR=()
declare -a BTOP=()
declare -a BINST=()

# ---- blocks 列表：dir:top[:inst]；缺 inst 从 blocks.tsv 补 --------------------
norm_blocks(){
  [ -n "$BLOCKS" ] || BLOCKS=$(awk '!/^#/ && NF>=2 {printf "%s:%s:%s ", $1, $2, ($3==""?$2:$3)}' "$BLOCK_TSV")
  for s in $BLOCKS; do
    local d t i rest
    d=${s%%:*}; rest=${s#*:}; t=${rest%%:*}
    if [ "$rest" = "$t" ]; then i=""; else i=${rest#*:}; fi
    if [ -z "$i" ] && [ -f "$BLOCK_TSV" ]; then
      i=$(awk -v t="$t" '!/^#/ && $2==t {print $3; exit}' "$BLOCK_TSV")
    fi
    [ -n "$d" ] && [ -n "$t" ] || { log "bad block spec: $s"; exit 2; }
    [ -d "rtl/$d" ] || { log "block dir rtl/$d missing"; exit 2; }
    BSPEC+=("$d:$t"); BDIR+=("$d"); BTOP+=("$t"); BINST+=("${i:-$t}")
    # 只从文件表去掉块 top 源文件（块内部文件保留：同目录里可能有顶层 glue 模块，
    # 如 rtl/frontend/openpif_dbg_pb.sv、rtl/lsu/openpif_lsu_vec_intf.sv）。
    local tf=""
    [ -f "rtl/$d/$t.sv" ] && tf="rtl/$d/$t.sv"
    if [ -z "$tf" ]; then
      for cand in rtl/$d/*/"$t.sv"; do [ -f "$cand" ] && { tf=$cand; break; }; done
    fi
    # 同参 wrapper 不是 rtl/ 里的文件（wrapper 写进 rtl/ 会污染所有人的文件表）：
    # 由 GEN_EXTRA_FILES 显式给出，按 basename == <top>.sv 认领。
    if [ -z "$tf" ] && [ -n "${GEN_EXTRA_FILES:-}" ]; then
      for _x in ${GEN_EXTRA_FILES//,/ }; do
        [ "$(basename "$_x")" = "$t.sv" ] && [ -f "$_x" ] && { tf=$_x; break; }
      done
    fi
    [ -n "$tf" ] || { log "block top source not found: rtl/$d/**/$t.sv（或 GEN_EXTRA_FILES 里的 <top>.sv）"; exit 2; }
    # 参数化块（module 头里有 #( 参数表）不能从顶层文件表剔除：elaborate 需要源码，
    # 否则 ELAB-343。它们的 ddc 必须用 utils/synth/gen_block_wrapper.py 同参 wrapper 编译，
    # 否则 LINK-17（见台账 E2-3）。非参数化块剔除 top 源即可让 elaborate 复用 ddc。
    local _isparam
    _isparam=$(python3 - "$tf" "$t" <<'PYEOF'
import re, sys
src=open(sys.argv[1], encoding='utf-8', errors='replace').read()
m=re.search(r'\bmodule\s+'+re.escape(sys.argv[2])+r'\b', src)
if not m: print(0); raise SystemExit
i=m.end(); h=src.find('#(', i); p=src.find('(', i)
print(1 if (h != -1 and (p == -1 or h < p)) else 0)
PYEOF
)
    if [ "$_isparam" = 0 ] && [ "${tf#rtl/}" != "$tf" ]; then
      GEN_EXCLUDE_FILES="${GEN_EXCLUDE_FILES:+$GEN_EXCLUDE_FILES,}$tf"
    else
      log "block $t is parameterized ⇒ keep its source in top filelist (needs same-param wrapper ddc)"
    fi
  done
}
_excl_args=()
[ -n "$EXCL_DIRS" ] && _excl_args=(--exclude-dir "$EXCL_DIRS")
norm_blocks
log "stage=$STAGE top=$TOP period=$PERIOD ns effort=$EFFORT(vt=$DC_USE_VT) out=$OUT"
# medium = classic compile（不 ungroup、不做 compile_ultra 的数百相位）。台账 E2-4 明确 top
# 阶段要用 full；这里只告警不改默认（避免静默换掉别人脚本的既有口径）。
if [ "$STAGE" = top ] && [ "$EFFORT" = medium ]; then
  log "WARN: --stage top 用 medium(classic compile)；台账 E2-4 的顶层基线是 full(compile_ultra)，"
  log "      medium 的 WNS/area 不可与 full 读数直接比。需要 QoR 时加 --effort full。"
fi
log "blocks: ${BSPEC[*]}"
for _bs in "${BSPEC[@]}"; do
  [ "$_bs" = "lsu:openpif_lsu" ] && log "WARN: lsu:openpif_lsu 整块已知 3.4h+ 不收敛；L1D 时序请改用 bash utils/synth/l1d_block.sh（openpif_l1d 子块）"
done
HOST=${DC_HOST:-${EDA_NODE:-远端节点}}
DC_HOST_EFFECTIVE=$HOST
log "rroot=$RROOT host=$HOST"

# dc_synth 的 AGENT_TAG 决定远端根与作业名；DC_RROOT 显式给绝对路径避免 HOME 池。
export AGENT_TAG="$TAG" DC_RROOT="$RROOT" DC_USE_VT="$DC_USE_VT"
[ -n "$LSF_EXTRA_ARG" ] && export DC_LSF_EXTRA="${DC_LSF_EXTRA:-} $LSF_EXTRA_ARG"

blk_wd(){ printf 'blk_%s_%s' "$1" "${2#openpif_}"; }

# blk_ddc_path <dir> <top> <wd>：定位块 ddc（stdout 为空 = 没有）。
#   1) --block-ddc 显式映射（<top>=<path>，可重复/逗号分隔）——参数化块的人工口径；
#   2) 标准产物 $OUT/blocks/<wd>/netlist/<top>.ddc；
#   3) 同参 wrapper 产物（gen_block_wrapper.py 生成 openpif_sf_wrap_<top> 后按 wrapper 名编译，
#      ddc 落在 blk_<dir>_sf_<top>/ 或 blk_<dir>_<wrapper>/）；
# 缺了这一层时 wrapper ddc 无法原样流到顶层（必须先人工改名），F5 的另一半。
blk_ddc_path(){
  local d=$1 t=$2 wd=$3 ov p
  for ov in ${BDDC_OVERRIDE//,/ }; do
    case "$ov" in
      "$t="*) [ -s "${ov#*=}" ] && { printf '%s' "${ov#*=}"; return 0; } ;;
    esac
  done
  p="$OUT/blocks/$wd/netlist/$t.ddc"
  [ -s "$p" ] && { printf '%s' "$p"; return 0; }
  local w="${t#openpif_}"
  for p in "$OUT/blocks/blk_${d}_sf_${w}"/netlist/*.ddc \
           "$OUT/blocks/blk_${d}_openpif_sf_wrap_${w}"/netlist/*.ddc \
           "$OUT/blocks"/blk_"${d}"_*/netlist/openpif_sf_wrap_"${w}".ddc; do
    [ -s "$p" ] && { printf '%s' "$p"; return 0; }
  done
  return 0
}

# ---- 块级 -------------------------------------------------------------------
run_blocks(){
  local sub="" d t n_skip=0
  for idx in "${!BSPEC[@]}"; do
    d=${BDIR[$idx]}; t=${BTOP[$idx]}
    local wd; wd=$(blk_wd "$d" "$t"); [ -n "$RUN_TAG" ] && wd="${wd}_$RUN_TAG"
    if [ "$REUSE" = 1 ]; then
      local f="$OUT/blocks/$wd/netlist/$t.ddc"
      # dc_synth 只在 $OUT/<stage-root>/dc_qor.json 写一份汇总（不写 <wd>/dc_qor.json），
      # 旧判据读的 <wd>/dc_qor.json 永远不存在 ⇒ --reuse-ddc 恒不命中、静默重编全部块（F6）。
      # 复用条件：块 ddc 存在 + 汇总 json 的 period / rtl_fp 与本次一致（F6b：RTL 改过后
      # 复用旧 ddc 会拼出"能 link 但语义过期"的网表）。
      local q="$OUT/blocks/dc_qor.json"
      local cur_fp; cur_fp=$(bash utils/rtl_fingerprint.sh 2>/dev/null | head -1 || true)
      if [ -s "$f" ] && [ -f "$q" ] && python3 - "$q" "$PERIOD" "${cur_fp:-}" <<'PY' >/dev/null 2>&1
import json,sys
q=json.load(open(sys.argv[1])); prov=q.get("provenance") or {}
period_ok = str(prov.get("period_ns")) == sys.argv[2]
fp = sys.argv[3]
fp_ok = (not fp) or str(prov.get("rtl_fp")) == fp
raise SystemExit(0 if q.get("valid") and period_ok and fp_ok else 1)
PY
      then log "reuse block ddc: $d:$t"; n_skip=$((n_skip+1)); continue; fi
      [ -s "$f" ] && log "reuse rejected for $d:$t（period/rtl_fp/valid 与本次不符，重编）"
    fi
    sub="$sub $d:$t"
  done
  if [ -z "$sub" ]; then
    log "blocks: all $((${#BSPEC[@]})) reused from $OUT/blocks"
    return 0
  fi
  log "blocks: submit$sub"
  local t0 t1
  t0=$(date +%s)
  EFFORT=$DC_EFFORT RUN_TAG="$RUN_TAG" DC_WATCHDOG_KILL=0 DEADLINE=${BLOCK_DEADLINE:-7200} DC_WALL=${DC_WALL:-02:00} \
    IN_DELAY=${IN_DELAY:-0.030} OUT_DELAY=${OUT_DELAY:-0.040} \
    bash utils/dc_synth.sh --stage blocks --blocks "$sub" --period "$PERIOD" \
         --sdc utils/synth/sdc/openpif_block_0p4.sdc \
         "${_excl_args[@]}" \
         --out "$OUT/blocks" || { RC=$?; die "dc_synth blocks rc=$RC"; }
  t1=$(date +%s)
  echo "$((t1-t0))" > "$OUT/blocks/wall_s.txt"
  if [ "$DRY" = 1 ]; then log "dry-run: blocks tcl generated, stop"; return 0; fi
  # 逐块检查 ddc + qor
  local miss=""
  for idx in "${!BSPEC[@]}"; do
    d=${BDIR[$idx]}; t=${BTOP[$idx]}
    local wd; wd=$(blk_wd "$d" "$t"); [ -n "$RUN_TAG" ] && wd="${wd}_$RUN_TAG"
    [ -s "$OUT/blocks/$wd/netlist/$t.ddc" ] || miss="$miss $wd(ddc)"
    [ -s "$OUT/blocks/$wd/report/qor.rpt" ] || miss="$miss $wd(qor)"
  done
  [ -z "$miss" ] || { RC=5; die "blocks missing:$miss"; }
  log "blocks done in $((t1-t0))s"
}

# ---- bottom-up 顶层 ----------------------------------------------------------
make_bu_tcl(){
  local tcl=$1
  python3 - "$tcl" "$OUT" <<'PY'
import os, sys
tcl, out = sys.argv[1], sys.argv[2]
ns = {
    '@TOP@': os.environ['SF_TOP'],
    '@PERIOD@': os.environ['SF_PERIOD'],
    '@UNC@': os.environ['SF_UNC'],
    '@UNC_HOLD@': os.environ['SF_UNC_HOLD'],
    '@IO@': os.environ['SF_IO'],
    '@IO_MIN@': os.environ['SF_IO_MIN'],
    '@EFFORT@': os.environ['SF_EFFORT'],
    '@PHASE@': os.environ['SF_PHASE'],
    '@FILELIST@': os.environ['SF_FILELIST'],
    '@DEFINES@': os.environ['SF_DEFINES'],
    '@BLOCK_DDC@': os.environ['SF_BLOCK_DDC'],
    '@SDC_FILE@': os.environ['SF_SDC_FILE'],
    '@SDC_REL@': os.environ['SF_SDC_REL'],
    '@SDC_SHA@': os.environ['SF_SDC_SHA'],
    '@BUS_RATIO@': os.environ.get('SF_BUS_RATIO', '1'),
    '@IN_DELAY@': os.environ.get('SF_IN_DELAY', '0.030'),
    '@OUT_DELAY@': os.environ.get('SF_OUT_DELAY', '0.040'),
}
s = open('utils/synth/bu_top.tcl.in', encoding='utf-8').read()
for k, v in ns.items():
    s = s.replace(k, v)
left = [k for k in ns if k in s]
if left:
    sys.exit('unreplaced placeholders: %s' % left)
open(tcl, 'w', encoding='utf-8').write(s)
print(tcl)
PY
}

run_top(){
  # 需要所有块 ddc（除非显式 DC_BU_ALLOW_PARTIAL=1）
  local miss="" idx d t wd f
  for idx in "${!BSPEC[@]}"; do
    d=${BDIR[$idx]}; t=${BTOP[$idx]}; wd=$(blk_wd "$d" "$t")
    f=$(blk_ddc_path "$d" "$t" "$wd")
    [ -n "$f" ] || miss="$miss $wd"
  done
  if [ -n "$miss" ]; then
    log "top: missing block ddc:$miss"
    [ "${DC_BU_ALLOW_PARTIAL:-0}" = 1 ] || { RC=5; die "blocks incomplete（先跑 --stage blocks 或给 DC_BU_ALLOW_PARTIAL=1）"; }
  fi
  # 把本地 ddc 推到自己 RROOT 的 run/<wd>/ 下（不依赖上一轮远端残留），再生成 tcl。
  local spec=""
  for idx in "${!BSPEC[@]}"; do
    d=${BDIR[$idx]}; t=${BTOP[$idx]}; wd=$(blk_wd "$d" "$t")
    local lf; lf=$(blk_ddc_path "$d" "$t" "$wd")
    [ -n "$lf" ] || continue
    local rf="$RROOT/run/$wd/netlist/$t.ddc"
    ssh "$DC_HOST_EFFECTIVE" "mkdir -p $RROOT/run/$wd/netlist" >/dev/null 2>&1 || die "ssh mkdir $wd"
    rsync -a "$lf" "$DC_HOST_EFFECTIVE:$rf" >/dev/null || die "rsync ddc $wd"
    spec="$spec [list $t $rf ${BINST[$idx]}]"
    case "$lf" in
      */openpif_sf_wrap_*) log "top: block $t uses same-param wrapper ddc $(basename "$lf") ⇒ bu_top 按实例名绑定并 rename" ;;
    esac
  done
  [ -n "$spec" ] || { RC=5; die "top: no block ddc available"; }

  local tcl="$OUT/top_bu.tcl"
  # SF_DEFINES 必须与块级同一份：dc_synth 的块级宏来自环境 SYN_DEFINES，只设 shell 变量
  # 不 export 时块与顶层宏集会不一致（P2-15）⇒ 这里先 export 再派生。
  export SYN_DEFINES="${SYN_DEFINES:-}"
  local sdc_rel="${SDC_TOP#../../src/}" sdc_sha
  [ -f "$sdc_rel" ] || { RC=2; die "top SDC missing: $sdc_rel"; }
  sdc_sha=$(sha256sum "$sdc_rel" | awk '{print $1}')
  SF_TOP="$TOP" SF_PERIOD="$PERIOD" SF_UNC=${UNC_NS:-0.05} \
  SF_UNC_HOLD=${UNC_HOLD_NS:-0.03} SF_IO="$IO" SF_IO_MIN="${IO_MIN:-}" \
  SF_EFFORT="$EFFORT" SF_PHASE="$PHASE" SF_FILELIST="filelist.f" SF_DEFINES="$DEFINES_NORM" \
  SF_BLOCK_DDC="$spec" SF_BUS_RATIO="${BUS_RATIO:-1}" \
  SF_SDC_FILE="../../src/$sdc_rel" SF_SDC_REL="$sdc_rel" SF_SDC_SHA="$sdc_sha" \
  SF_IN_DELAY="${IN_DELAY:-0.030}" SF_OUT_DELAY="${OUT_DELAY:-0.040}" \
  make_bu_tcl "$tcl" >/dev/null || die "generate bu tcl"
  log "top: bu tcl -> $tcl (blocks=$(echo "$spec" | wc -w))"
  if [ "$DRY" = 1 ]; then
    log "dry-run: skip submission; tcl and glue filelist are in $OUT"
    return 0
  fi

  local t0 t1
  t0=$(date +%s)
  EFFORT=$DC_EFFORT DC_WATCHDOG_KILL=0 DEADLINE=${BLOCK_DEADLINE:-7200} DC_WALL=${DC_WALL:-02:00} \
    GEN_EXCLUDE_FILES="$GEN_EXCLUDE_FILES" \
    bash utils/dc_synth.sh --stage link --top "$TOP" --period "$PERIOD" \
         --early-tcl "$tcl" --early-sdc "$sdc_rel" --exclude-file "$GEN_EXCLUDE_FILES" "${_excl_args[@]}" \
         --out "$OUT/top" || { RC=$?; die "dc_synth top rc=$RC"; }
  t1=$(date +%s)
  echo "$((t1-t0))" > "$OUT/top/wall_s.txt"
  if [ "$PHASE" = probe ]; then
    local plog="$OUT/top/top_link/run.log"
    grep -nE 'BU_BIND|BU_INST|BU_DDC_CHILD|BU_FAIL_BIND' "$plog" 2>/dev/null | sed 's/^/[flow] /' >&2 || true
    if ! grep -qE '^BU_PROBE_DONE' "$plog" 2>/dev/null; then
      RC=6; die "bind probe did not complete (see $plog)"
    fi
    log "bind probe done (no netlist expected): $plog"
    return 0
  fi
  local v="$OUT/top/top_link/netlist/$TOP.syn.v"
  [ -s "$v" ] || { RC=5; die "top netlist missing: $v"; }
  if awk '/^ERROR-BU:/ || /^BU_FAIL_BIND .*[^ ]/' "$OUT/top/top_link/run.log" 2>/dev/null | head -1 | grep -q .; then
    RC=6; die "top binding incomplete (see $OUT/top/top_link/run.log)"
  fi
  log "top netlist: $v ($(stat -c %s "$v") bytes, wall $((t1-t0))s)"
}

# ---- 增量 -------------------------------------------------------------------
run_incr(){
  local seed=${SEED_DDC:-$OUT/top/top_link/netlist/$TOP.ddc}
  [ -s "$seed" ] || { RC=5; die "incremental: seed ddc missing ($seed)；先跑 --stage top 或用 --seed-ddc"; }
  log "incremental: seed=$seed top=$TOP"
  if [ "$DRY" = 1 ]; then log "dry-run: incremental not submitted"; return 0; fi
  local t0 t1
  t0=$(date +%s)
  ALLOW_FULL_CORE=1 EFFORT=full DC_WATCHDOG_KILL=0 DEADLINE=${DEADLINE:-21600} \
    bash utils/dc_synth.sh --stage incr_ddc --top "$TOP" --period "$PERIOD" \
         --seed-ddc "$seed" --out "$OUT/incr" || { RC=$?; die "dc_synth incr_ddc rc=$RC"; }
  t1=$(date +%s)
  echo "$((t1-t0))" > "$OUT/incr/wall_s.txt"
  [ -s "$OUT/incr/top_incr_ddc/netlist/$TOP.ddc" ] || { RC=5; die "incremental ddc missing"; }
  log "incremental done in $((t1-t0))s"
}

# ---- 统一 dc_qor.json / provenance ------------------------------------------
finalize(){
  SF_RUN_TAG="$RUN_TAG" python3 - "$OUT" "$TAG" "$STAGE" "$PERIOD" "$EFFORT" "$TOP" "${BSPEC[*]:-}" "$ROOT" <<'PY'
import glob, json, os, re, subprocess, sys, hashlib, time
out, tag, stage, period, effort, top, blocks, root = sys.argv[1:9]
def rd(p):
    return open(p, encoding='utf-8', errors='replace').read() if os.path.isfile(p) else ''
def sha(p):
    try: return hashlib.sha256(open(p,'rb').read()).hexdigest()
    except Exception: return None
def qor_of(d, wd):
    q = {}
    j = os.path.join(d, wd, 'dc_qor.json')
    if os.path.isfile(j):
        q = json.load(open(j))
    else:
        # publish_qor 只在 stage 根写一份 dc_qor.json（不写 <wd>/）⇒ 回退读根 json；
        # run 匹配时整体采用，否则（blocks 多块共享一份）至少继承本次调用的 provenance。
        j2 = os.path.join(d, 'dc_qor.json')
        if os.path.isfile(j2):
            try:
                jq = json.load(open(j2))
            except Exception:
                jq = {}
            if jq.get('run') in (None, wd):
                q = jq
            elif isinstance(jq.get('provenance'), dict):
                q = {'provenance': jq.get('provenance')}
    w = os.path.join(d, 'wall_s.txt')
    if os.path.isfile(w):
        try: q['stage_wall_s'] = float(open(w).read().strip())
        except Exception: pass
    # 直接从报告补齐（per-block dc_qor.json 不在 <wd>/ 下，publish_qor 只写 OUT 根一份）
    qrep = rd(os.path.join(d, wd, 'report', 'qor.rpt'))
    if qrep:
        m = re.search(r'Design\s+WNS:\s+(-?[0-9.]+)\s+TNS:\s+(-?[0-9.]+)\s+Number of Violating Paths:\s+([0-9]+)', qrep)
        if m:
            q.setdefault('wns_ns', float(m.group(1))); q.setdefault('tns_ns', float(m.group(2))); q.setdefault('viol', int(m.group(3)))
        lv = [float(x) for x in re.findall(r'Levels of Logic:\s+([0-9.]+)', qrep)]
        if lv: q.setdefault('levels', max(lv))
        m = re.search(r'Overall Compile Wall Clock Time:\s+([0-9.]+)', qrep)
        if m: q.setdefault('compile_wall_s', float(m.group(1)))
        m = re.search(r'Overall Compile Time:\s+([0-9.]+)', qrep)
        if m: q.setdefault('compile_cpu_s', float(m.group(1)))
    # WNS 取 timing.rpt 的最小 slack（与 dc_synth 同口径）；qor.rpt 的 Design WNS 是分组汇总，
    # 符号可能与最差路径相反（VT=0 A/B 实测：timing −0.0753 vs qor +0.0753）。
    trep = rd(os.path.join(d, wd, 'report', 'timing.rpt'))
    if trep:
        sl = [float(x) for x in re.findall(r'slack \((?:VIOLATED|MET)(?::[^)]*)?\)\s+(-?[0-9.]+)', trep)]
        if sl: q['wns_ns'] = min(sl)
    arep = rd(os.path.join(d, wd, 'report', 'area.rpt'))
    if arep:
        m = re.search(r'Total cell area:\s+([0-9.]+)', arep)
        if m: q.setdefault('area_um2', float(m.group(1)))
        m = re.search(r'Number of cells:\s+([0-9]+)', arep)
        if m: q.setdefault('cells', int(m.group(1)))
    log = rd(os.path.join(d, wd, 'run.log'))
    m = re.search(r'^BU_SUMMARY top=\S+ cells_mapped=(\d+) unmapped_leaf=(\d+) area_um2=([0-9.]+)', log, re.M)
    if m:
        q['cells'] = int(m.group(1)); q['unmapped_leaf'] = int(m.group(2)); q['area_um2'] = float(m.group(3))
    m = re.search(r'^HIER_SUMMARY .*cells_mapped=(\d+) area_um2=([0-9.]+)', log, re.M)
    if m:
        q['cells'] = int(m.group(1)); q['area_um2'] = float(m.group(2))
    return q
units = []
if stage in ('all','blocks'):
    for idx, spec in enumerate(blocks.split()):
        d, t = spec.split(':')[:2]
        wd = 'blk_%s_%s' % (d, t[len('openpif_'):] if t.startswith('openpif_') else t)
        if os.environ.get('SF_RUN_TAG'): wd += '_' + os.environ['SF_RUN_TAG']
        u = {'kind': 'block', 'block': d, 'top': t, 'run': wd}
        u.update(qor_of(os.path.join(out, 'blocks'), wd))
        u['valid'] = bool(u.get('area_um2') and u.get('cells') and u.get('wns_ns') is not None)
        units.append(u)
if stage in ('all','top','incremental'):
    if stage != 'incremental':
        u = {'kind': 'top', 'top': top, 'run': 'top_link'}
        u.update(qor_of(os.path.join(out, 'top'), 'top_link'))
        # top 的 valid 由 dc_synth 标 false（stage=link）；这里按产物重新判定
        nl = os.path.join(out, 'top', 'top_link', 'netlist', top + '.syn.v')
        top_log = rd(os.path.join(out, 'top', 'top_link', 'run.log'))
        bu_ok = ('BU_SUMMARY' in top_log) and ('ERROR-BU:' not in top_log) and ('BU_DONE' in top_log)
        u['valid'] = bool(os.path.isfile(nl) and os.path.getsize(nl) > 0 and bu_ok and not u.get('unmapped_leaf'))
        u['netlist'] = os.path.relpath(nl, out) if os.path.isfile(nl) else None
        units.append(u)
    else:
        u = {'kind': 'incremental', 'top': top, 'run': 'top_incr_ddc'}
        u.update(qor_of(os.path.join(out, 'incr'), 'top_incr_ddc'))
        # incremental 的 dc_qor（stage=incr_ddc）自带 valid；同时要求 ddc/netlist 真的落地，
        # 否则 main.get('valid') 恒 False ⇒ 增量产物永远"无效"（P2-14）。
        incr_ddc = os.path.join(out, 'incr', 'top_incr_ddc', 'netlist', top + '.ddc')
        incr_v = os.path.join(out, 'incr', 'top_incr_ddc', 'netlist', top + '.syn.v')
        u['valid'] = bool(u.get('valid') and os.path.isfile(incr_ddc)
                          and os.path.isfile(incr_v) and os.path.getsize(incr_v) > 0)
        units.append(u)

# 顶层单元为主；同时保留全部单元
main = next((u for u in reversed(units) if u.get('kind') in ('top','incremental')), units[-1] if units else {})
try:
    head = subprocess.check_output(['git','-C',root,'rev-parse','HEAD'], text=True).strip()
    dirty = bool(subprocess.check_output(['git','-C',root,'status','--porcelain'], text=True).strip())
except Exception:
    head, dirty = None, None
# P0-3：实际选用的 SDC 与 known-SDC 清点表分开记录（清点表不是使用证明）。
_mpv = main.get('provenance') if isinstance(main.get('provenance'), dict) else {}
_sdc_file_used = _mpv.get('sdc_file')
_sdc_sha_used = _mpv.get('sdc_sha256')
_sdc_track_used = _mpv.get('constraint_track')
_sdc_prov = _mpv.get('sdc_provenance')
_bu_rel = _bu_sha = None
if main.get('kind') == 'top':
    _tlog = rd(os.path.join(out, 'top', 'top_link', 'run.log'))
    _mb = re.search(r'^BU_SDC:\s*source\s+\S+(?:\s+rel=(\S+))?(?:\s+sha256=([0-9a-fA-F]{64}))?', _tlog, re.M)
    if _mb:
        _bu_rel = _mb.group(1) if _mb.group(1) else None
        _bu_sha = _mb.group(2).lower() if _mb.group(2) else None
        if not _sdc_file_used:
            _sdc_file_used = _bu_rel
        if not _sdc_sha_used:
            _sdc_sha_used = _bu_sha
_sdc_mismatch = bool(
    (_bu_rel and _sdc_file_used and _bu_rel != _sdc_file_used) or
    (_bu_sha and _sdc_sha_used and _bu_sha != str(_sdc_sha_used).lower()))
if _sdc_mismatch:
    _sdc_prov = 'mismatch'
elif not _sdc_prov:
    _sdc_prov = 'ok' if (_sdc_file_used and _sdc_sha_used) else 'missing'
if _sdc_mismatch and main.get('kind') == 'top':
    main['valid'] = False
q = {
    'wns_ns': main.get('wns_ns'), 'tns_ns': main.get('tns_ns'), 'viol': main.get('viol'),
    'area_um2': main.get('area_um2'), 'levels': main.get('levels'), 'cells': main.get('cells'),
    'valid': bool(main.get('valid', False)),
    'stage': stage, 'top': top, 'effort': effort, 'period_ns': float(period), 'dc_use_vt': int(os.environ.get('DC_USE_VT') or 1),
    'wall_s': {u.get('kind') + (':' + u.get('block','') if u.get('kind')=='block' else ''): u.get('stage_wall_s') for u in units},
    'compile_wall_s': main.get('compile_wall_s'),
    'units': units,
    'provenance': {
        'generator': 'utils/synth/synth_flow.sh', 'tag': tag,
        'script_sha256': sha(os.path.join(root, 'utils/synth/synth_flow.sh')),
        'dc_synth_sha256': sha(os.path.join(root, 'utils/dc_synth.sh')),
        'gen_filelist_sha256': sha(os.path.join(root, 'utils/synth/gen_filelist.py')),
        'git_head': head, 'git_dirty': dirty,
        'block_list': blocks, 'dc_rroot': os.environ.get('DC_RROOT'),
        'filelist_sha256': sha(os.path.join(out, 'blocks', 'filelist.snapshot.f')) or sha(os.path.join(out, 'top', 'filelist.snapshot.f')),
        # P0-3：实际约束本次产物（main unit）的 SDC（来自 dc_qor provenance，并与 top BU_SDC
        # 日志交叉校验）；下方 known_sdc_hashes 只是三份标准 SDC 的清点参考，不是使用证明。
        'sdc_file_used': _sdc_file_used,
        'sdc_sha256_used': _sdc_sha_used,
        'constraint_track_used': _sdc_track_used,
        'sdc_provenance': _sdc_prov,
        'sdc_bu_rel': _bu_rel,
        'sdc_bu_sha256': _bu_sha,
        'known_sdc_hashes': {name: sha(os.path.join(root, p)) for name, p in (
            ('signoff', 'designs/sdc/openpif_core_signoff_0p4.sdc'),
            ('block', 'utils/synth/sdc/openpif_block_0p4.sdc'),
            ('top_generated', 'synth/openpif_core_top/generate_sdc/openpif_core_top.sdc'),
        ) if os.path.exists(os.path.join(root, p))},
        'period_ns': period, 'in_delay_ns': os.environ.get('IN_DELAY', '0.02'),
        'out_delay_ns': os.environ.get('OUT_DELAY', '0.02'),
        # SRAM 文件表视图：area/WNS 只有同视图才可比（dc_synth 的 SRAM_VIEW）。
        'sram_view': os.environ.get('SRAM_VIEW') or 'blackbox',
        # setup/hold 不确定度（[setup, hold]）；dc_synth 内联与 bu_top/glue 模板同源。
        'unc_ns': [os.environ.get('UNC_NS') or '0.05', os.environ.get('UNC_HOLD_NS') or '0.03'],
        'min_lib': os.environ.get('DC_MIN_DB') or None,
        'io_min_ns': os.environ.get('IO_MIN') or None,
        'dc_use_vt': int(os.environ.get('DC_USE_VT') or 1),
        'lib_target': os.environ.get('DC_DB'), 'lib_lvt': os.environ.get('DC_LVT'), 'lib_ulvt': os.environ.get('DC_ULVT'), 'timestamp': time.strftime('%Y-%m-%dT%H:%M:%S%z'),
    },
}
json.dump(q, open(os.path.join(out, 'dc_qor.json'), 'w'), indent=2)
print('[flow] dc_qor.json valid=%s wns=%s ns tns=%s ns area=%s um^2 levels=%s cells=%s count' % (
    q['valid'], q['wns_ns'], q['tns_ns'], q['area_um2'], q['levels'], q['cells']))
PY
}

# ---- 主流程 -----------------------------------------------------------------
# finalize 失败必须让脚本失败：旧实现 finalize 抛异常后紧接着的 log "done" 是最后一条
# 命令 ⇒ rc=0，日志还写 done（F1 的静默路径）。
finalize_all(){
  finalize || { RC=5; die "finalize failed（未产出 $OUT/dc_qor.json）"; }
  [ -s "$OUT/dc_qor.json" ] || { RC=5; die "missing $OUT/dc_qor.json"; }
}
if [ "$FINALIZE_ONLY" = 1 ]; then
  finalize_all
  log "done: $OUT/dc_qor.json (finalize-only)"
  exit 0
fi
case "$STAGE" in
  blocks) run_blocks ;;
  top)    run_blocks_already=0
          # top 只消费已有块 ddc：不自动重编（保证 provenance 明确）
          run_top ;;
  incremental) run_incr ;;
  all)    run_blocks; run_top ;;
esac
finalize_all
log "done: $OUT/dc_qor.json"
