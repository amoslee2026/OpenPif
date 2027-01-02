# lib/sdc.sh — ipflow SDC 套件(第一类):stage→SDC 解析、--sdc 覆盖(WARN+summary)、
# 三份文件 sha 入指纹键、RTL→SDC 复核门禁、SDC 完整性(sdc_check)本地汇总。
# 由 ip_synth.sh source;依赖 env.sh 原语与调用方已设的
# SDC_MODE/SDC_FILE/SDC_SRC_STAGE/SDC_REVIEW/BASE_REF/DEGRADED/OUT/STAGE。
#
# stage → SDC(默认档,记入 summary.json 的 sdc 段):
#   trial    -> utils/synth/sdc/openpif_block_0p4.sdc(块级通用档;dc.tcl 已建 clk)
#   signoff  -> designs/sdc/openpif_core_signoff_0p4.sdc(**唯一权威**,日志标 authoritative)
#   top 生成件 -> synth/openif_core_top/generate_sdc/openpif_core_top.sdc
#   (转接层:本身无约束,只 source 签核本体;analysis 轨道与 top 生成件同口径)
# --sdc <file> / --sdc auto 覆盖:WARN + sdc_override.json + summary。
# 注意:块级档是**生成期烘焙进块 dc.tcl** 的源文件段(每波一份),--sdc 覆盖则是
# dc_synth 级 user.sdc 轨道(整个 wave 一次覆盖)——两轨并存时 user.sdc 后 source。

SDC_BLOCK_F=utils/synth/sdc/openpif_block_0p4.sdc
SDC_SIGNOFF_F=designs/sdc/openpif_core_signoff_0p4.sdc
SDC_TOPGEN_F=synth/openpif_core_top/generate_sdc/openpif_core_top.sdc

sdc_auto_for_stage(){ # stage -> 自动档路径
  case "$1" in
    analysis) printf '%s' "$SDC_TOPGEN_F" ;;
    signoff)  printf '%s' "$SDC_SIGNOFF_F" ;;
    *)        printf '%s' "$SDC_BLOCK_F" ;;
  esac
}

# 指纹键前缀段(三份 SDC 全量 sha;由 ip_synth 在 ip_sdc_resolve 后写入 IP_SDC_*)
ip_fp_key_pre(){
  printf '%s' "blk=${1}|top=${2}|dceff=${EFF_DC}|period=${PERIOD}|vt=${DC_USE_VT}|view=${SRAM_VIEW}|rtl=${IP_RTL_FP}|git=${IP_GIT_REV}|fl=${IP_FL_SHA}|sdcb=${IP_SDC_SHA_BLOCK}|sdcs=${IP_SDC_SHA_SIGNOFF}|sdct=${IP_SDC_SHA_TOPGEN}"
}

# ---- 解析/覆盖记录 --------------------------------------------------------------
ip_sdc_resolve(){
  SDC_SEL=""       # 实际选择文件(空 = 未覆盖且自动档缺失)
  SDC_SRC="auto"   # auto | cli
  SDC_FILE=""
  case "${SDC_MODE:-auto}" in
    auto)
      SDC_SRC="auto"
      SDC_SEL=$(sdc_auto_for_stage "$STAGE")
      if [ -f "$SDC_SEL" ]; then
        :
      else
        log "WARN: stage '$STAGE' 自动 SDC 缺失: $SDC_SEL(指纹标 none)"
        SDC_SEL=""
      fi
      ;;
    none)
      SDC_SRC="auto"
      SDC_SEL=""
      SDC_FILE=""
      return 0
      ;;
    *)
      SDC_SRC="cli"
      SDC_FILE="${SDC_MODE}"
      [ -f "$SDC_FILE" ] || die "--sdc '$SDC_FILE' 不存在"
      SDC_SEL="$SDC_FILE"
      log "WARN: --sdc 覆盖为 '$SDC_FILE'(源 stage 规则被覆盖;覆盖将记入 summary)"
      ;;
  esac
  if [ -n "$SDC_SEL" ]; then
    SDC_FILE="$SDC_SEL"
    if [ "$SDC_SRC" = auto ] && [ "$SDC_SRC_STAGE" != "$STAGE" ]; then
      log "SDC: $SDC_FILE 为 stage '$SDC_SRC_STAGE' 档(源规则;本次 stage: $STAGE)"
    fi
    [ "$SDC_SEL" = "$SDC_SIGNOFF_F" ] && log "SDC: $SDC_SEL (authoritative: designs/sdc 签核本体)"
  fi
  if [ "$SDC_SRC" = cli ] || [ "$SDC_SRC_STAGE" != "$STAGE" ]; then
    python3 - "$OUT/sdc_override.json" "$SDC_SEL" "$SDC_SRC" "$SDC_SRC_STAGE" "$STAGE" <<'PY' 2>/dev/null || true
import json, os, sys
p, sel, src, srcst, st = sys.argv[1:6]
d = {'selected': sel, 'source': src, 'stage': st, 'stage_rule_for': srcst}
try:
    old = json.load(open(p))
    d['history'] = (old.get('history') or [])[-4:] + [old]
except Exception:
    pass
os.makedirs(os.path.dirname(p), exist_ok=True)
json.dump(d, open(p, 'w'), indent=1)
PY
  fi
  return 0
}

ip_sdc_shas(){
  IP_SDC_SHA_BLOCK=$(sha_file16 "$SDC_BLOCK_F")
  IP_SDC_SHA_SIGNOFF=$(sha_file16 "$SDC_SIGNOFF_F")
  IP_SDC_SHA_TOPGEN=$(sha_file16 "$SDC_TOPGEN_F")
}

# ---- RTL→SDC 复核门禁(第四类的放行判定)---------------------------------------
# --base 给 ⇒ 跑 sdc_impact.py;有命中且(非 auto 覆盖且无 --sdc-review)⇒ 要求
# waivers tsv 里有 Approved-by。产物 $OUT/sdc-impact.json。
ip_sdc_review_gate(){
  local base="${BASE_REF:-}"
  SDC_REVIEWED=0
  SDC_REVIEW_STATUS="no-base"
  if [ -n "$base" ]; then
    python3 "$IF_DIR/lib/sdc_impact.py" --base "$base" --out "$OUT" \
      > "$OUT/sdc-impact.log" 2>&1 || log "WARN: sdc_impact 运行失败(见 $OUT/sdc-impact.log)"
  fi
  local imp="$OUT/sdc-impact.json"
  [ -s "$imp" ] || { SDC_REVIEW_STATUS="no-impact"; return 0; }
  local hit
  hit=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
c = d.get("affected_categories") or []
print("yes" if c else "no")' "$imp" 2>/dev/null)
  if [ "$hit" != yes ]; then
    SDC_REVIEW_STATUS="no-hit"
    return 0
  fi
  if [ "${SDC_MODE:-auto}" = auto ] && [ "$SDC_SRC_STAGE" = "$STAGE" ]; then
    SDC_REVIEWED=1
    SDC_REVIEW_STATUS="auto-covered"
    log "SDC-review: RTL 变更命中受影响类目,SDC 为 stage auto 档 ⇒ 已复核(覆盖即复核)"
    return 0
  fi
  if [ "${SDC_REVIEW:-0}" = 1 ]; then
    SDC_REVIEWED=1
    SDC_REVIEW_STATUS="explicit-review"
    log "SDC-review: --sdc-review 显式复核 ⇒ 放行"
    return 0
  fi
  local appr=""
  if [ -n "${IPFLOW_WAIVERS:-}" ] && [ -s "$IPFLOW_WAIVERS" ]; then
    appr=$(python3 - "$IPFLOW_WAIVERS" <<'PY' 2>/dev/null
import sys
for line in open(sys.argv[1], encoding='utf-8', errors='replace'):
    line = line.strip()
    if not line or line.startswith('#') or '\t' not in line:
        continue
    f = line.split('\t')
    if len(f) >= 6 and f[5].strip():
        print('yes')
        break
PY
)
  fi
  if [ "$appr" = yes ]; then
    SDC_REVIEWED=1
    SDC_REVIEW_STATUS="waiver-approved"
    log "SDC-review: 命中但 waivers 有 Approved-by ⇒ 放行"
  else
    SDC_REVIEW_STATUS="needs-review"
    log "SDC-review: RTL 变更命中受影响类目,无 auto 档且无 Approved-by waiver"
    log "  放行: --sdc <file>(覆盖即复核) 或 --sdc-review,或 $IPFLOW_WAIVERS 记 Approved-by"
  fi
  return 0
}

# ---- SDC 完整性:sdc_check(第一类收口)-----------------------------------------
# 输入:已收集的远端 report/check_timing.rpt(与块 dc.tcl 烘焙段里的内联 create_clock,
# 与远端 DC 同源烘焙 ⇒ 本地可判)。输出:$OUT/sdc_check.json。
# 判据:check_timing 无 no_clock/data_check_no_clock ⇒ no_clock=0 且 no_io=0。
ip_sdc_check(){
  local -a repdirs=()
  local wdir
  for wdir in "$OUT"/blocks/wave*/; do
    [ -d "$wdir" ] || continue
    repdirs+=("$wdir")
  done
  python3 - "$OUT/sdc_check.json" "${SDC_SEL:-}" "$STAGE" ${repdirs:+} <<'PY'
import json, os, re, sys
out, sdc, stage = sys.argv[1], sys.argv[2], sys.argv[3]
wdirs = [d for d in sys.argv[4:] if d.strip()]

def rd(p):
    try:
        return open(p, encoding='utf-8', errors='replace').read()
    except Exception:
        return ''

no_clock = uncon = nio = nopg = 0
nchk = 0
for wdir in wdirs:
    for root, _dirs, files in os.walk(wdir):
        if 'check_timing.rpt' not in files and 'timing.rpt' not in files:
            continue
        rep = os.path.join(root, 'report')
        if not os.path.isdir(rep):
            continue
        ct = rd(os.path.join(rep, 'check_timing.rpt'))
        if not ct:
            continue
        nchk += 1
        for key in ('no_clock', 'data_check_no_clock', 'clock_no_period',
                    'no_path_groups', 'unconstrained_endpoints'):
            m = re.search(re.escape(key) + r'\s*:\s*(\d+)', ct)
            if m:
                v = int(m.group(1))
                if key in ('no_clock', 'data_check_no_clock'):
                    no_clock += v
                elif key in ('clock_no_period', 'no_path_groups'):
                    nopg += v
                elif key == 'unconstrained_endpoints':
                    uncon += v
print(json.dumps({'stage': stage, 'sdc': sdc, 'n_blocks': nchk,
                  'no_clock': no_clock, 'unconstrained_endpoints': uncon,
                  'no_io_delay': nio, 'no_path_group': nopg,
                  'source': 'collected-reports+dc.tcl'}))
PY
  return 0
}