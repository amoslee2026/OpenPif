#!/usr/bin/env bash
# =============================================================================
# ip_bottomup.sh — OpenPif bottom-up 完整 IP 综合流程（2026-12-17）
#
# 目标：从叶子块开始，按 synth/bottomup/blocks.tsv 的父/子层次逐级综合，最后在
# openpif_core_top 上只编 glue；每个子模块作业硬上限 2h（DEADLINE=7200 + LSF -W 02:00）。
#
# SDC 单一事实源：
#   * 叶子块 / 父块（lsu、issue）glue：utils/synth/sdc/openpif_block_0p4.sdc
#   * 全核 top glue：designs/sdc/openpif_core_signoff_0p4.sdc
# 两者分别由 dc_synth --sdc（块）或 bu_top.tcl.in source（glue）加载，不再复制约束。
# P0-3：glue 调 dc_synth 时显式传 --early-sdc <canonical SDC>，bu.tcl 模板填入
# @SDC_REL@/@SDC_SHA@ 并打印 BU_SDC: source ... rel=<rel> sha256=<full sha> 自证。
#
# 用法：
#   bash utils/synth/ip_bottomup.sh --stage plan
#   bash utils/synth/ip_bottomup.sh --stage blocks --dry-run
#   bash utils/synth/ip_bottomup.sh --stage glue --dry-run
#   bash utils/synth/ip_bottomup.sh --stage all --period 0.400 --jobs 4 --out logs/synth/ip_bottomup-x
#   bash utils/synth/ip_bottomup.sh --stage sta
# 并发：叶子按 --jobs（默认 4）并发；每个节点独立 OUT/nodes/<n>、DC_RROOT/<n>、
#       AGENT_TAG=<tag>_<node>（避免并发共用 LATEST 发布目录）。DEADLINE/--jobs 均可覆写。
# 自动复用/增量：
#   * provenance-gated 自动复用（默认开）：扫描 logs/synth/ip_bottomup-*/nodes/<n>
#     + 当前 OUT；leaf 按 RTL 依赖闭包/SRAM 输入/wrapper/SDC/周期/effort/VT/IO/define
#     指纹匹配则直接复用 ddc（含报告），glue 按子 ddc 哈希 + bu_top 模板 + SDC 等匹配复用。
#   * 仅约束字段变化（RTL/wrapper/基础口径不变）时自动走 dc_synth --stage incr_ddc
#     --seed-ddc <旧 ddc> 增量优化；改了 RTL 的节点才全量重编。
#   * --no-reuse / --no-incremental 可关闭；--jobs、DEADLINE 等仍可覆写。
#
# 产物：<out>/nodes/<name>/{blk_*,top_link}/...、<out>/wrappers/、<out>/status.tsv、<out>/logs/
# =============================================================================
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../.." && pwd)
cd "$ROOT" || exit 2
. utils/paths.sh
exec </dev/null
log(){ printf '[ip-bu] %s\n' "$*" >&2; }
die(){ log "FAIL: $*"; exit "${RC:-2}"; }

STAGE=plan
DRY=0
PERIOD=0.400
TAG=${AGENT_TAG:-IpBU}
MANIFEST=synth/bottomup/blocks.tsv
TOP=openpif_core_top
OUT=""
BUDGET_S=${BLOCK_BUDGET_S:-7200}
JOBS=${JOBS:-4}
DC_WALL=${DC_WALL:-02:00}
CORNERS=${CORNERS:-tt}
IN_DELAY=${IN_DELAY:-0.030}
OUT_DELAY=${OUT_DELAY:-0.040}
export IN_DELAY OUT_DELAY
REUSE=${REUSE:-1}
INCREMENTAL=${INCREMENTAL:-1}
AREA_OPT=${DC_AREA_OPT:-1}
case "$AREA_OPT" in 0|1) ;; *) die "bad DC_AREA_OPT: $AREA_OPT" ;; esac
COMPILE_STRATEGY=legacy
[ "$AREA_OPT" = 1 ] && COMPILE_STRATEGY=area_min
export DC_AREA_OPT
ONLY=""
SDC_BLOCK=utils/synth/sdc/openpif_block_0p4.sdc
SDC_TOP=designs/sdc/openpif_core_signoff_0p4.sdc
RROOT=${DC_RROOT:-${EDA_RROOT_BASE:+$EDA_RROOT_BASE/pd/designs/ip-bottomup-$TAG}}

while [ $# -gt 0 ]; do
  case "$1" in
    --stage)   STAGE=$2; shift 2 ;;
    --period)  PERIOD=$2; shift 2 ;;
    --out)     OUT=$2; shift 2 ;;
    --tag)     TAG=$2; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --block-budget|--budget) BUDGET_S=$2; shift 2 ;;
    --jobs)    JOBS=$2; shift 2 ;;
    --no-reuse) REUSE=0; shift ;;
    --no-incremental) INCREMENTAL=0; shift ;;
    --only)    ONLY=$2; shift 2 ;;
    --corners) CORNERS=$2; shift 2 ;;
    -h|--help) sed -n '2,44p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done
case "$STAGE" in plan|blocks|glue|all|sta) ;; *) die "bad --stage $STAGE" ;; esac
[ -f "$MANIFEST" ] || die "manifest missing: $MANIFEST"
[ -f "$SDC_BLOCK" ] || die "block SDC missing: $SDC_BLOCK"
[ -f "$SDC_TOP" ] || die "top SDC missing: $SDC_TOP"
[ -n "$RROOT" ] || die "set DC_RROOT or EDA_RROOT_BASE"
case "$BUDGET_S" in ''|*[!0-9]*) die "bad budget: $BUDGET_S" ;; esac
case "$JOBS" in ''|*[!0-9]*|0) die "bad --jobs: $JOBS" ;; esac
if [ "$BUDGET_S" -gt 7200 ]; then BUDGET_S=7200; log "budget clamped to 7200s (2h hard cap)"; fi
EFF_IO_MIN=${IO_MIN:-$(awk -v p="$PERIOD" 'BEGIN{printf "%.4f", p*0.0125}')}
UNC_SETUP=${UNC_NS:-0.05}
UNC_HOLD=${UNC_HOLD_NS:-0.03}
# canonical defines：SYNTHESIS 恒在首位且去重（避免调用方 SYN_DEFINES 已含 SYNTHESIS 时重复），
# reuse key 与 bu_top 模板共用同一串（P0-3 G3）。
DEFINES_NORM="SYNTHESIS"
for _d in ${SYN_DEFINES:-}; do
  case " $DEFINES_NORM " in
    *" $_d "*) ;;
    *) DEFINES_NORM="$DEFINES_NORM $_d" ;;
  esac
done
REUSE_COMMON=(--period "$PERIOD" --effort "${EFFORT:-full}" --vt "${DC_USE_VT:-1}" \
  --sram-view blackbox --in-delay "$IN_DELAY" --out-delay "$OUT_DELAY" \
  --io-min "$EFF_IO_MIN" --unc-setup "$UNC_SETUP" --unc-hold "$UNC_HOLD" \
  --defines "$DEFINES_NORM" --compile-strategy "$COMPILE_STRATEGY")
OUT=${OUT:-logs/synth/ip_bottomup-$TAG-$(date +%Y%m%d-%H%M%S)}
mkdir -p "$OUT/logs" "$OUT/wrappers" "$OUT/nodes"
: > "$OUT/status.tsv"
printf 'name\tstage\tstatus\trc\twall_s\tout\n' >> "$OUT/status.tsv"

row_of(){ awk -F'|' -v n="$1" '!/^#/ && NF>=5 && $1==n {print; exit}' "$MANIFEST"; }
field(){ awk -F'|' -v n="$1" -v c="$2" '!/^#/ && NF>=5 && $1==n {print $c; exit}' "$MANIFEST"; }
has_children(){ awk -F'|' -v n="$1" '!/^#/ && NF>=5 && $5==n {f=1} END{exit !f}' "$MANIFEST"; }
children_of(){ awk -F'|' -v p="$1" '!/^#/ && NF>=5 && $5==p {print $1}' "$MANIFEST"; }
node_src(){ # <dir> <top> → repo-relative source file
  local d=$1 t=$2 f
  f="rtl/$d/$t.sv"; [ -f "$f" ] && { echo "$f"; return 0; }
  for f in rtl/$d/*/"$t.sv"; do [ -f "$f" ] && { echo "$f"; return 0; }; done
  return 1
}
is_param(){ # <src> <top> → 0/1 (uses python3)
  python3 - "$1" "$2" <<'PY'
import re, sys
s=open(sys.argv[1],encoding='utf-8',errors='replace').read()
m=re.search(r'\bmodule\s+'+re.escape(sys.argv[2])+r'\b', s)
if not m: print(0); raise SystemExit
i=m.end(); h=s.find('#(', i); p=s.find('(', i)
print(1 if (h != -1 and (p == -1 or h < p)) else 0)
PY
}
record(){ printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" >> "$OUT/status.tsv"; }
selected(){ local n=$1; [ -z "$ONLY" ] && return 0; case ",$ONLY," in *",$n,"*) return 0 ;; *) return 1 ;; esac; }

make_leaf_key(){ # <keyfile> <n> <synth_top> <ddc_top> <wd> <rtl_src> <wrapper> <sdc>
  local key=$1 n=$2 synth_top=$3 ddc_top=$4 wd=$5 rtl=$6 wrap=$7 sdc=$8
  local args=(--key-out "$key" --kind leaf --node "$n" --synth-top "$synth_top" \
    --ddc-top "$ddc_top" --wd "$wd" --rtl "$rtl" --sdc "$sdc" "${REUSE_COMMON[@]}")
  [ -n "$wrap" ] && args+=(--wrapper "$wrap")
  python3 utils/synth/ip_reuse.py make-key "${args[@]}" >/dev/null
}

cand_dirs_for(){ # <node>；当前 OUT 优先，历史 ip_bottomup-*/nodes/<node> 按新到旧
  local n=$1 out_abs d abs_d
  out_abs=$(realpath -m "$OUT/nodes/$n")
  printf '%s\n' "$OUT/nodes/$n"
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    [ -d "$d" ] || continue
    abs_d=$(realpath -m "$d")
    [ "$abs_d" = "$out_abs" ] && continue
    printf '%s\n' "${d#./}"
  done < <(find logs/synth -maxdepth 3 -type d -path "*/nodes/$n" -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2-)
}

upload_leaf_ddc(){ # <n> <out> <wd> <ddc_top>
  local n=$1 out=$2 wd=$3 dtop=$4 host=${DC_HOST:-${EDA_NODE:-}}
  [ -n "$host" ] || { log "WARN: leaf $n: no DC_HOST/EDA_NODE; skip remote ddc upload"; return 1; }
  timeout 30 ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" "mkdir -p $RROOT/$n/run/$wd/netlist" >/dev/null 2>&1 || return 1
  rsync -a "$out/$wd/netlist/$dtop.ddc" "$host:$RROOT/$n/run/$wd/netlist/$dtop.ddc" >/dev/null || return 1
}

try_reuse_leaf(){ # <n> <out> <wd> <ddc_top> <keyfile>; sets INC_SEED/INC_NOTE; rc 0/2/1
  local n=$1 out=$2 wd=$3 dtop=$4 key=$5
  local cand res rc abs_cand abs_out
  INC_SEED=""; INC_NOTE=""
  abs_out=$(realpath -m "$out")
  while IFS= read -r cand; do
    [ -d "$cand" ] || continue
    res=$(python3 utils/synth/ip_reuse.py check --key "$key" --cand "$cand" 2>/dev/null); rc=$?
    case "$rc" in
      0)
        log "leaf $n: reuse ($res) <- $cand"
        abs_cand=$(realpath -m "$cand")
        if [ "$abs_cand" != "$abs_out" ]; then
          mkdir -p "$out/$wd"
          rsync -a --delete "$cand/$wd/netlist/" "$out/$wd/netlist/" >/dev/null || { log "WARN: leaf $n: copy netlist failed"; continue; }
          rsync -a --delete "$cand/$wd/report/" "$out/$wd/report/" >/dev/null || true
          [ -f "$cand/dc_qor.json" ] && cp -f "$cand/dc_qor.json" "$out/dc_qor.json"
        fi
        if ! upload_leaf_ddc "$n" "$out" "$wd" "$dtop"; then
          log "WARN: leaf $n: reuse candidate $cand but remote ddc upload failed"; continue
        fi
        cp -f "$key" "$out/reuse_meta.json"
        record "$n" leaf reuse 0 0 "$out/$wd/netlist/$dtop.ddc"
        return 0 ;;
      10)
        if [ "$INCREMENTAL" = 1 ] && [ -z "$INC_SEED" ]; then
          INC_SEED="$cand"; INC_NOTE="$res"
        fi ;;
    esac
  done < <(cand_dirs_for "$n")
  [ -n "$INC_SEED" ] && return 2
  return 1
}

run_incr_leaf(){ # <n> <synth_top> <extra> <wd> <ddc_top> <out> <seed_cand> <keyfile>
  local n=$1 synth_top=$2 extra=$3 wd=$4 dtop=$5 out=$6 seed=$7 key=$8
  local seed_ddc="$seed/$wd/netlist/$dtop.ddc"
  if [ ! -s "$seed_ddc" ]; then log "leaf $n: incr seed ddc missing ($seed_ddc)"; return 1; fi
  log "leaf $n: incremental from $seed ($INC_NOTE) seed=$seed_ddc"
  local inc_out="$out/incr" t0 t1 rc src
  t0=$(date +%s)
  ALLOW_FULL_CORE=1 AGENT_TAG="${TAG}_${n}" DC_RROOT="$RROOT/$n" EFFORT="${EFFORT:-full}" DC_USE_VT="${DC_USE_VT:-1}" DC_AREA_OPT="$AREA_OPT" \
    N="${N:-8}" MEM="${MEM:-64000}" DEADLINE="$BUDGET_S" DC_WALL="$DC_WALL" \
    IN_DELAY="$IN_DELAY" OUT_DELAY="$OUT_DELAY" GEN_EXTRA_FILES="$extra" \
    bash utils/dc_synth.sh --stage incr_ddc --top "$synth_top" --period "$PERIOD" \
      --sram-view blackbox --sdc "$SDC_BLOCK" --seed-ddc "$seed_ddc" \
      --out "$inc_out" > "$OUT/logs/$n.incr.log" 2>&1
  rc=$?; t1=$(date +%s)
  src="$inc_out/top_incr_ddc"
  if [ $rc -ne 0 ] || [ ! -s "$src/netlist/${synth_top}.ddc" ] || [ ! -s "$src/report/qor.rpt" ] \
      || ! jq -e '.valid == true' "$inc_out/dc_qor.json" >/dev/null 2>&1; then
    log "leaf $n: incremental FAIL rc=$rc ($((t1-t0))s) -> fallback full compile"
    record "$n" leaf incr_fail "$rc" "$((t1-t0))" "$src"
    return 1
  fi
  mkdir -p "$out/$wd"
  rsync -a --delete "$src/netlist/" "$out/$wd/netlist/" >/dev/null
  rsync -a --delete "$src/report/" "$out/$wd/report/" >/dev/null
  [ -f "$inc_out/dc_qor.json" ] && cp -f "$inc_out/dc_qor.json" "$out/dc_qor.json"
  if ! upload_leaf_ddc "$n" "$out" "$wd" "$dtop"; then
    log "leaf $n: incremental remote upload failed -> fallback full compile"
    return 1
  fi
  cp -f "$key" "$out/reuse_meta.json"
  record "$n" leaf incr 0 "$((t1-t0))" "$out/$wd/netlist/${dtop}.ddc"
  log "leaf $n incr done $((t1-t0))s -> $out/$wd/netlist/${dtop}.ddc"
  return 0
}

# wrapper helper: 参数化块/父块按 manifest overrides 生成同参 wrapper（回显 wrapper 路径；
# 无 overrides 时输出为空串）。parent glue 与 leaf 共用，保证 elaborate 参数与顶层实例一致。
ensure_wrapper(){ # <name> <dir> <top> <overrides> → echo wrapper path
  local n=$1 d=$2 t=$3 ov=$4 wt w src
  case "$ov" in ''|-) return 0 ;; esac
  wt="openpif_sf_wrap_${n}"
  w="$OUT/wrappers/${wt}.sv"
  if [ "$DRY" = 1 ] || [ ! -f "$w" ]; then
    src=$(node_src "$d" "$t") || die "missing RTL for $n ($d/$t)"
    python3 utils/synth/gen_block_wrapper.py --rtl "$src" --module "$t" \
      --wrap-name "$wt" --out "$w" --overrides "$ov" >/dev/null || return 1
  fi
  printf '%s' "$w"
}

# wrapper: synth_top may be wrapper name; returns "<synth_top>|<extra_file>|<synth_wd>|<ddc_name>"
leaf_targets(){ # <name> → echoes "synth_top extra_file synth_wd ddc_top"
  local n=$1 d t ov short
  d=$(field "$n" 2); t=$(field "$n" 3); ov=$(field "$n" 6)
  synth_top=$t; extra=""
  if [ -n "${ov:-}" ] && [ "$ov" != "-" ]; then
    extra=$(ensure_wrapper "$n" "$d" "$t" "$ov") || return 1
    synth_top="openpif_sf_wrap_${n}"
  fi
  short=${synth_top#openpif_}
  echo "$synth_top|$extra|blk_${d}_${short}|$synth_top"
}

# parent glue 节点含 overrides 时，glue 编译的 wrapper/输出名
glue_top_of(){ # <parent_name> → wrapper name if overrides else manifest top
  local c=$1 ov
  ov=$(field "$c" 6)
  if [ -n "$ov" ] && [ "$ov" != "-" ]; then
    printf 'openpif_sf_wrap_%s' "$c"
  else
    field "$c" 3
  fi
}

run_leaf(){
  local n=$1 d t inst parent ov src extra synth_top wd ddc_top
  row=$(row_of "$n"); d=$(field "$n" 2); t=$(field "$n" 3); ov=$(field "$n" 6)
  IFS='|' read -r synth_top extra wd ddc_top <<<"$(leaf_targets "$n")" || return 1
  local out="$OUT/nodes/$n"
  local ddc="$out/$wd/netlist/$ddc_top.ddc"
  local src_rtl key="$out/.reuse_key.json" have_key=0
  src_rtl=$(node_src "$d" "$t" 2>/dev/null || true)
  if [ "$DRY" = 0 ] && [ -n "$src_rtl" ]; then
    mkdir -p "$out"
    if make_leaf_key "$key" "$n" "$synth_top" "$ddc_top" "$wd" "$src_rtl" "$extra" "$SDC_BLOCK"; then
      have_key=1
    else
      log "WARN: leaf $n: reuse key generation failed"
    fi
  fi
  if [ "$DRY" = 0 ] && [ "$REUSE" = 1 ] && [ "$have_key" = 1 ]; then
    local rr=0
    try_reuse_leaf "$n" "$out" "$wd" "$ddc_top" "$key" || rr=$?
    if [ "$rr" -eq 0 ]; then return 0; fi
    if [ "$rr" -eq 2 ] && [ "$INCREMENTAL" = 1 ]; then
      if run_incr_leaf "$n" "$synth_top" "$extra" "$wd" "$ddc_top" "$out" "$INC_SEED" "$key"; then return 0; fi
    fi
  fi
  log "leaf $n: $d:$synth_top budget=${BUDGET_S}s wall=$DC_WALL $( [ "$DRY" = 1 ] && echo '[dry]' )"
  if [ "$DRY" = 1 ]; then record "$n" leaf dry 0 0 "$out"; return 0; fi
  local t0 t1 rc
  t0=$(date +%s)
  AGENT_TAG="${TAG}_${n}" DC_RROOT="$RROOT/$n" EFFORT="${EFFORT:-full}" DC_USE_VT="${DC_USE_VT:-1}" DC_AREA_OPT="$AREA_OPT" \
    N="${N:-8}" MEM="${MEM:-64000}" DEADLINE="$BUDGET_S" DC_WALL="$DC_WALL" \
    IN_DELAY="${IN_DELAY:-0.030}" OUT_DELAY="${OUT_DELAY:-0.040}" \
    GEN_EXTRA_FILES="$extra" \
    bash utils/dc_synth.sh --stage blocks --blocks "$d:$synth_top" --period "$PERIOD" \
      --sram-view blackbox --sdc "$SDC_BLOCK" --out "$out" > "$OUT/logs/$n.log" 2>&1
  rc=$?; t1=$(date +%s)
  if [ $rc -ne 0 ] || [ ! -s "$ddc" ]; then
    log "leaf $n FAIL rc=$rc ddc=$ddc"; record "$n" leaf FAIL "$rc" "$((t1-t0))" "$ddc"; return 1
  fi
  if [ "$have_key" = 1 ]; then
    cp -f "$key" "$out/reuse_meta.json"
  elif [ -n "$src_rtl" ]; then
    make_leaf_key "$out/reuse_meta.json" "$n" "$synth_top" "$ddc_top" "$wd" "$src_rtl" "$extra" "$SDC_BLOCK" >/dev/null 2>&1 || true
  fi
  record "$n" leaf ok "$rc" "$((t1-t0))" "$ddc"
  log "leaf $n done $((t1-t0))s -> $ddc"
}

render_bu_tcl(){ # <out_tcl> <top> <sdc_rel> <block_spec> <period>
  local out=$1 t=$2 sdc=$3 spec=$4 per=$5
  local sdc_canon="${sdc#../../src/}" sdc_sha
  [ -f "$sdc_canon" ] || { log "render_bu_tcl: SDC missing: $sdc_canon"; return 1; }
  sdc_sha=$(sha256sum "$sdc_canon" | awk '{print $1}')
  SF_TOP="$t" SF_PERIOD="$per" SF_UNC="${UNC_NS:-0.05}" SF_UNC_HOLD="${UNC_HOLD_NS:-0.03}" \
  SF_IO="${IN_DELAY:-0.030}" SF_IO_MIN="${IO_MIN:-$per*0.0125}" SF_EFFORT="${EFFORT:-full}" \
  SF_AREA_OPT="$AREA_OPT" \
  SF_PHASE="full" SF_FILELIST="filelist.f" SF_DEFINES="$DEFINES_NORM" \
  SF_BLOCK_DDC="$spec" SF_SDC_FILE="$sdc" SF_SDC_REL="$sdc_canon" SF_SDC_SHA="$sdc_sha" \
  SF_BUS_RATIO="${BUS_RATIO:-1}" \
  SF_IN_DELAY="$IN_DELAY" SF_OUT_DELAY="$OUT_DELAY" \
  python3 - "$out" <<'PY'
import os, sys
out=sys.argv[1]
ns={'@TOP@':os.environ['SF_TOP'],'@PERIOD@':os.environ['SF_PERIOD'],'@UNC@':os.environ['SF_UNC'],
    '@UNC_HOLD@':os.environ['SF_UNC_HOLD'],'@IO@':os.environ['SF_IO'],'@IO_MIN@':os.environ['SF_IO_MIN'],
    '@EFFORT@':os.environ['SF_EFFORT'],'@AREA_OPT@':os.environ['SF_AREA_OPT'],
    '@PHASE@':os.environ['SF_PHASE'],'@FILELIST@':os.environ['SF_FILELIST'],
    '@DEFINES@':os.environ['SF_DEFINES'],'@BLOCK_DDC@':os.environ['SF_BLOCK_DDC'],
    '@SDC_FILE@':os.environ['SF_SDC_FILE'],'@SDC_REL@':os.environ['SF_SDC_REL'],
    '@SDC_SHA@':os.environ['SF_SDC_SHA'],'@BUS_RATIO@':os.environ['SF_BUS_RATIO'],
    '@IN_DELAY@':os.environ['SF_IN_DELAY'],'@OUT_DELAY@':os.environ['SF_OUT_DELAY']}
s=open('utils/synth/bu_top.tcl.in',encoding='utf-8').read()
for k,v in ns.items(): s=s.replace(k,v)
left=[k for k in ns if k in s]
if left: sys.exit('unreplaced placeholders: %s' % left)
open(out,'w',encoding='utf-8').write(s)
PY
}

# returns remote ddc path + remote wd for a child node already synthesized
child_remote_ddc(){ # <child_name> → echoes remote ddc path
  local c=$1 ptop pwd top
  if has_children "$c"; then
    top=$(glue_top_of "$c"); echo "$RROOT/$c/run/top_link/netlist/${top}.ddc"
  else
    IFS='|' read -r synth_top extra wd ddc_top <<<"$(leaf_targets "$c")"
    echo "$RROOT/$c/run/$wd/netlist/${ddc_top}.ddc"
  fi
}

run_glue_node(){ # <name|TOP> <top> <dir-for-node> <children space list> <sdc_remote_rel> [overrides]
  local n=$1 ptop=$2 d=$3 kids=$4 sdc_rel=$5 ov=${6:-}
  local out="$OUT/nodes/$n" spec="" excl="" miss="" c cd ct cwd
  local synth_top="$ptop" extra=""
  # canonical repo-relative SDC path (caller may pass the remote-relative ../../src/... form)
  local sdc_local="${sdc_rel#../../src/}"
  local -a child_args=()
  if [ -n "$ov" ] && [ "$ov" != "-" ]; then
    extra=$(ensure_wrapper "$n" "$d" "$ptop" "$ov") || return 1
    synth_top="openpif_sf_wrap_${n}"
  fi
  for c in $kids; do
    cd=$(field "$c" 2); ct=$(field "$c" 3); cwd=$(field "$c" 4)
    local rd; rd=$(child_remote_ddc "$c")
    local lddc
    if has_children "$c"; then lddc="$OUT/nodes/$c/top_link/netlist/$(glue_top_of "$c").ddc"
    else IFS='|' read -r st ex wd dt <<<"$(leaf_targets "$c")"; lddc="$OUT/nodes/$c/$wd/netlist/${dt}.ddc"; fi
    if [ "$DRY" = 0 ]; then [ -s "$lddc" ] || miss="$miss $c($lddc)"; fi
    child_args+=(--child "$c=$lddc")
    spec="$spec [list $ct $rd $cwd]"
    local src; src=$(node_src "$cd" "$ct" 2>/dev/null || true)
    if [ -n "$src" ] && [ "$(is_param "$src" "$ct")" = 0 ]; then
      excl="${excl:+$excl,}$src"
    fi
  done
  [ -z "$miss" ] || { log "glue $n missing child ddc:$miss"; return 1; }
  mkdir -p "$out"
  local key="$out/.reuse_key.json" have_key=0
  if [ "$DRY" = 0 ]; then
    local key_args=(--key-out "$key" --kind glue --node "$n" --synth-top "$synth_top" \
      --sdc "$sdc_local" --bu-top utils/synth/bu_top.tcl.in "${REUSE_COMMON[@]}")
    [ -n "$extra" ] && key_args+=(--wrapper "$extra")
    key_args+=("${child_args[@]}")
    if python3 utils/synth/ip_reuse.py make-key "${key_args[@]}" >/dev/null; then
      have_key=1
    else
      log "WARN: glue $n: reuse key generation failed"
    fi
    if [ "$REUSE" = 1 ] && [ "$have_key" = 1 ]; then
      local cand res rc abs_cand abs_out host
      abs_out=$(realpath -m "$out")
      while IFS= read -r cand; do
        [ -d "$cand/top_link" ] || continue
        res=$(python3 utils/synth/ip_reuse.py check --key "$key" --cand "$cand" 2>/dev/null); rc=$?
        if [ "$rc" -eq 0 ]; then
          log "glue $n: reuse ($res) <- $cand"
          abs_cand=$(realpath -m "$cand")
          if [ "$abs_cand" != "$abs_out" ]; then
            mkdir -p "$out/top_link"
            rsync -a --delete "$cand/top_link/netlist/" "$out/top_link/netlist/" >/dev/null || { log "WARN: glue $n: copy netlist failed"; continue; }
            rsync -a --delete "$cand/top_link/report/" "$out/top_link/report/" >/dev/null || true
            [ -f "$cand/dc_qor.json" ] && cp -f "$cand/dc_qor.json" "$out/dc_qor.json"
          fi
          host=${DC_HOST:-${EDA_NODE:-}}
          if [ -n "$host" ]; then
            timeout 30 ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" "mkdir -p $RROOT/$n/run/top_link/netlist" >/dev/null 2>&1 || { log "WARN: glue $n: remote mkdir failed"; continue; }
            rsync -a "$out/top_link/netlist/${synth_top}.ddc" "$host:$RROOT/$n/run/top_link/netlist/${synth_top}.ddc" >/dev/null || { log "WARN: glue $n: remote ddc upload failed"; continue; }
          fi
          cp -f "$key" "$out/reuse_meta.json"
          record "$n" glue reuse 0 0 "$out/top_link/netlist/${synth_top}.syn.v"
          return 0
        fi
      done < <(cand_dirs_for "$n")
    fi
  fi
  local tcl="$out/bu.tcl"
  render_bu_tcl "$tcl" "$synth_top" "$sdc_rel" "$spec" "$PERIOD" || return 1
  local np=0
  case "$ov" in ''|-) ;; *) np=$(echo $ov | wc -w) ;; esac
  log "glue $n: top=$synth_top children=$(echo $kids | wc -w) params=$np budget=${BUDGET_S}s wall=$DC_WALL $( [ "$DRY" = 1 ] && echo '[dry]' )"
  if [ "$DRY" = 1 ]; then record "$n" glue dry 0 0 "$out"; return 0; fi
  local t0 t1 rc
  t0=$(date +%s)
  AGENT_TAG="${TAG}_${n}" DC_RROOT="$RROOT/$n" EFFORT="${EFFORT:-full}" DC_USE_VT="${DC_USE_VT:-1}" DC_AREA_OPT="$AREA_OPT" \
    MEM="${MEM_GLUE:-96000}" DEADLINE="$BUDGET_S" DC_WALL="$DC_WALL" \
    IN_DELAY="$IN_DELAY" OUT_DELAY="$OUT_DELAY" \
    GEN_EXCLUDE_FILES="$excl" GEN_EXTRA_FILES="$extra" \
    bash utils/dc_synth.sh --stage link --top "$synth_top" --period "$PERIOD" \
      --sram-view blackbox --early-tcl "$tcl" --early-sdc "$sdc_local" --out "$out" > "$OUT/logs/$n.log" 2>&1
  rc=$?; t1=$(date +%s)
  local nl="$out/top_link/netlist/${synth_top}.syn.v"
  if [ $rc -ne 0 ] || [ ! -s "$nl" ]; then
    log "glue $n FAIL rc=$rc nl=$nl"; record "$n" glue FAIL "$rc" "$((t1-t0))" "$nl"; return 1
  fi
  [ "$have_key" = 1 ] && cp -f "$key" "$out/reuse_meta.json"
  record "$n" glue ok "$rc" "$((t1-t0))" "$nl"
  log "glue $n done $((t1-t0))s -> $nl"
}

stage_blocks(){
  local n rc=0
  # 先物化 manifest 节点表：禁止在 process-substitution 的 while read 循环里跑
  # ssh/rsync/后台子 shell —— 子进程会继承并吞掉 manifest 管道（2026-12-17 实测：
  # 只启动 5 个 leaf 后循环 EOF，driver 进 wait 卡死）。
  local -a nodes=()
  mapfile -t nodes < <(awk -F'|' '!/^#/ && NF>=5 {print $1}' "$MANIFEST")
  # 叶子块按 JOBS 并发：每个节点各自独立 OUT/nodes/<n> 与 DC_RROOT/<n>，互不覆盖。
  if [ "$DRY" = 1 ] || [ "$JOBS" -le 1 ]; then
    for n in "${nodes[@]}"; do
      [ -n "$n" ] || continue
      has_children "$n" && continue
      selected "$n" || continue
      run_leaf "$n" || rc=1
    done
    return $rc
  fi
  # bash 4.4 兼容：不用 `wait -n -p`（5.1+ 才有），也不用 `jobs -rp`（已完成作业
  # 在非交互 shell 的 job table 里可能仍被计入导致 throttle 永不下降）⇒ 显式维护
  # active 列表，以 per-node .rc（每轮唯一 jdir，防旧 rc 污染）判定完成。
  local jdir="$OUT/.jobs/$(date +%Y%m%d-%H%M%S)-$$"
  local active=" " a keep nact
  mkdir -p "$jdir"
  for n in "${nodes[@]}"; do
    [ -n "$n" ] || continue
    has_children "$n" && continue
    selected "$n" || continue
    while :; do
      keep=" "
      for a in $active; do
        [ -f "$jdir/$a.rc" ] && continue
        keep="${keep}${a} "
      done
      active="$keep"
      nact=$(printf '%s' "$active" | wc -w)
      [ "$nact" -lt "$JOBS" ] && break
      sleep 2
    done
    ( run_leaf "$n"; echo $? > "$jdir/$n.rc" ) < /dev/null &
    active="${active}${n} "
  done
  wait
  for n in "${nodes[@]}"; do
    [ -n "$n" ] || continue
    has_children "$n" && continue
    selected "$n" || continue
    if [ ! -f "$jdir/$n.rc" ]; then
      log "leaf $n: missing rc file"; rc=1; continue
    fi
    local lrc; lrc=$(tr -d '[:space:]' < "$jdir/$n.rc")
    case "$lrc" in 0) ;; *) rc=1 ;; esac
  done
  return $rc
}
stage_glue(){
  local n rc=0
  local -a nodes=()
  mapfile -t nodes < <(awk -F'|' '!/^#/ && NF>=5 {print $1}' "$MANIFEST")
  # parent nodes (have children) in manifest order
  for n in "${nodes[@]}"; do
    [ -n "$n" ] || continue
    has_children "$n" || continue
    selected "$n" || continue
    local d ptop kids ov
    d=$(field "$n" 2); ptop=$(field "$n" 3); kids=$(children_of "$n" | tr '\n' ' ')
    ov=$(field "$n" 6)
    run_glue_node "$n" "$ptop" "$d" "$kids" "../../src/$SDC_BLOCK" "$ov" || rc=1
  done
  # full IP top glue
  local kids; kids=$(children_of "$TOP" | tr '\n' ' ')
  [ -n "$kids" ] || { log "no direct children for $TOP"; return 1; }
  selected top || return $rc
  run_glue_node top "$TOP" core "$kids" "../../src/$SDC_TOP" "" || rc=1
  return $rc
}
stage_sta(){
  local nl="$OUT/nodes/top/top_link/netlist/$TOP.syn.v"
  [ -s "$nl" ] || { log "STA netlist missing: $nl"; return 1; }
  log "STA: $nl corners=[$CORNERS]"
  if [ "$DRY" = 1 ]; then log "STA dry-run"; return 0; fi
  EDA_PROJ_DIR=${EDA_PROJ_DIR:-bottomup} STA_HOST="${STA_HOST:-${DC_HOST:-${EDA_NODE:-}}}" \
    bash utils/sta/run_signoff_sta.sh --netlist "$nl" --top "$TOP" \
    --corners "$CORNERS" --adapt 0
}

preflight(){
  [ "$DRY" = 1 ] && return 0
  [ "${DC_PREFLIGHT:-1}" = 0 ] && return 0
  [ -f utils/synth/remote_preflight.sh ] || return 0
  bash utils/synth/remote_preflight.sh || exit 3
}
case "$STAGE" in
  plan)
    echo "manifest: $MANIFEST"
    echo "sdc_block: $SDC_BLOCK"
    echo "sdc_top:   $SDC_TOP"
    echo "budget: ${BUDGET_S}s wall=$DC_WALL (per submodule hard cap <=2h) jobs=$JOBS reuse=$REUSE incremental=$INCREMENTAL${ONLY:+ only=$ONLY}"
    echo "nodes:"
    awk -F'|' '!/^#/ && NF>=5 {printf "  %-12s parent=%-18s dir=%-8s top=%s\n",$1,$5,$2,$3}' "$MANIFEST"
    echo "direct children of $TOP: $(children_of "$TOP" | tr '\n' ' ')"
    echo "parent nodes: $(awk -F'|' '!/^#/ && NF>=5 {print $1}' "$MANIFEST" | while read -r n; do has_children "$n" && printf '%s ' "$n"; done)" ;;
  blocks) preflight; stage_blocks ;;
  glue)   preflight; stage_glue ;;
  sta)    stage_sta ;;
  all)    preflight; stage_blocks || exit $?; stage_glue || exit $?; stage_sta || exit $? ;;
esac
[ "$DRY" = 1 ] && log "dry-run completed"
log "done ($STAGE)"
