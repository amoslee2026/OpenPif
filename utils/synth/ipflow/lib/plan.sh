# =============================================================================
# lib/plan.sh — 块枚举 / 波次 / 指纹缓存 / 状态机(state.json) / dry-run 计划
# 由 ip_synth.sh source;依赖 env.sh 与原语。
#
# 运行模型:一次 invocation 只处理一个 stage;blocks 按 --jobs 分波,每波一次
# `dc_synth --stage blocks`(dc_synth 内部逐块 bsub 并行并汇总等待),波内一块
# 一个远端工作目录 blk_<dir>_<top短名>[_<RUN_TAG>]。
# =============================================================================

# ---- blocks.tsv 枚举 ---------------------------------------------------------
# 输出块列表(dir<TAB>top);同一目录多行(不同 base_sha 配方)取首行。
enumerate_blocks(){
  local f=$IPFLOW_BLOCK_TSV
  [ -f "$f" ] || { log "blocks tsv not found: $f"; return 1; }
  awk -F'\t' '!/^#/ && NF>=2 && $1!="" && $2!="" {print $1"\t"$2}' "$f" \
    | awk '!seen[$1]++'
}

# ---- 选择 --------------------------------------------------------------------
# BLOCK_SEL: all | "dir[,dir...]" | "dir:top[,...]" | top 名
select_blocks(){
  local all b t s d tt found
  all=$(enumerate_blocks) || return 1
  BLOCK_SPECS=()
  if [ -z "$BLOCK_SEL" ] || [ "$BLOCK_SEL" = all ]; then
    while IFS=$'\t' read -r b t; do
      [ -n "$b" ] && [ -n "$t" ] || continue
      BLOCK_SPECS+=("$b:$t")
    done <<< "$all"
    return 0
  fi
  local -a sel=()
  for s in ${BLOCK_SEL//,/ }; do [ -n "$s" ] && sel+=("$s"); done
  for s in "${sel[@]}"; do
    if [ "${s#*:}" != "$s" ]; then d=${s%%:*}; tt=${s#*:}; else d="$s"; tt=""; fi
    found=""
    while IFS=$'\t' read -r b t; do
      if [ "$b" = "$d" ] || [ "$t" = "$d" ]; then found="$b:$t"; break; fi
    done <<< "$all"
    if [ -z "$found" ] && [ -n "$tt" ]; then found="$d:$tt"; fi
    [ -n "$found" ] || { log "unknown --block '$s'(blocks.tsv 无此块)"; return 1; }
    [ -d "rtl/${found%%:*}" ] || { log "block dir rtl/${found%%:*} missing"; return 1; }
    BLOCK_SPECS+=("$found")
  done
  return 0
}

# 波内远端工作目录名(必须与 dc_synth 的命名完全一致才能定位产物)
blk_wd(){ printf 'blk_%s_%s' "$1" "${2#openpif_}"; }
blk_wd_dir(){ # <b> <t> → $W 下的实际目录名(带 RUN_TAG 后缀;dc_synth 同名规则)
  local wd; wd=$(blk_wd "$1" "$2")
  [ -n "$RUN_TAG" ] && wd="${wd}_${RUN_TAG}"
  printf '%s' "$wd"
}

# ---- 指纹 / 缓存 ----------------------------------------------------------------
# key 覆盖「产物可确定的全部输入」:块、top、dc effort、period、rtl 指纹、rtl 子树
# rev、文件表 sha、sdc sha、sram 视图、多 Vt。命中即跳过提交并复用报告。
fp_key(){ # <b> <t> → 16 hex(三份 SDC 全量 sha 入键)
  local s
  s=$(ip_fp_key_pre "${1:-}" "${2:-}")
  printf '%s' "$(printf '%s' "$s" | sha256sum | cut -c1-16)"
}
cache_path(){ printf '%s/cache/%s.json' "$OUT" "$(fp_key "$1" "$2")"; }

cache_lookup(){ # <b> <t> → 0 命中(stdout: 条目 json)
  local p; p=$(cache_path "$1" "$2")
  [ -s "$p" ] || return 1
  python3 - "$p" <<'PY' 2>/dev/null || return 1
import json,sys
e=json.load(open(sys.argv[1]))
print(json.dumps(e,ensure_ascii=False))
PY
}
cache_store(){ # <b> <t> <json 单行>
  local p; p=$(cache_path "$1" "$2")
  python3 - "$p" "$3" <<'PY'
import json,os,sys
p,payload=sys.argv[1],sys.argv[2]
e=json.loads(payload)
e['created']=__import__('time').strftime('%Y-%m-%dT%H:%M:%S')
d=os.path.dirname(p); os.makedirs(d,exist_ok=True)
json.dump(e,open(p,'w'),indent=1)
PY
}

# ---- state.json -----------------------------------------------------------------
state_init(){
  python3 - "$OUT" "$RUN_TAG" "$STAGE" "$EFFORT_Q" "$EFF_DC" "$PERIOD" "$JOBS" "$TIMEOUT_MIN" "$IP_RTL_FP" "$IP_GIT_REV" "$IP_FL_SHA" "$IP_SDC_SHA" "${IP_SDC_SHA_BLOCK:-none}" "${IP_SDC_SHA_SIGNOFF:-none}" "${IP_SDC_SHA_TOPGEN:-none}" <<'PY'
import json,os,sys,time
out,tag,stage,eq,edc,per,jobs,tmo,fp,git,fl,sdc,sb,ss,st=sys.argv[1:16]
p=os.path.join(out,'state.json')
s={'blocks':{}}
if os.path.isfile(p):
    try: s=json.load(open(p))
    except Exception: s={'blocks':{}}
s['run']={'tag':tag,'stage':stage,'effort':eq,'dc_effort':edc,'period':float(per),
          'jobs':int(jobs),'timeout_min':int(tmo),'out':out,
          'rtl_fp':fp,'git_rtl':git,'filelist_sha':fl,
          'sdc_sha':sdc,'sdc_sha_block':sb,'sdc_sha_signoff':ss,'sdc_sha_topgen':st,
          'updated':time.strftime('%Y-%m-%dT%H:%M:%S')}
s.setdefault('blocks',{})
json.dump(s,open(p,'w'),indent=1)
PY
}
state_top(){ # <b> <t> 登记 top(幂等)
  python3 - "$OUT" "$1" "$2" <<'PY'
import json,os,sys
out,b,t=sys.argv[1:4]
p=os.path.join(out,'state.json')
s=json.load(open(p)) if os.path.isfile(p) else {'blocks':{}}
s.setdefault('blocks',{}).setdefault(b,{})
s['blocks'][b]['top']=t
json.dump(s,open(p,'w'),indent=1)
PY
}
state_set(){ # <b> <stage> <json 单行 payload>
  python3 - "$OUT" "$1" "$2" "$3" <<'PY'
import json,os,sys
out,b,st,payload=sys.argv[1:5]
p=os.path.join(out,'state.json')
s=json.load(open(p)) if os.path.isfile(p) else {'blocks':{}}
s.setdefault('blocks',{}).setdefault(b,{})
s['blocks'][b].setdefault('stages',{})
s['blocks'][b]['stages'][st]=json.loads(payload)
json.dump(s,open(p,'w'),indent=1)
PY
}
state_get(){ # <b> <stage> <field>
  python3 - "$OUT" "$1" "$2" "$3" <<'PY' 2>/dev/null || true
import json,os,sys
out,b,st,f=sys.argv[1:5]
p=os.path.join(out,'state.json')
if not os.path.isfile(p): sys.exit(0)
s=json.load(open(p))
u=((s.get('blocks') or {}).get(b) or {}).get('stages',{})
v=u.get(st,{})
print(v.get(f,'') if v.get(f) is not None else '')
PY
}

# ---- analysis tcl(报告不改网表:early-tcl 轨道,read_ddc 后只出报告并 exit)-----
gen_analysis_tcl(){ # <blk> <top> → $OUT/analysis/<blk>/analysis.tcl
  local b=$1 t=$2
  local d=$OUT/analysis/$b
  mkdir -p "$d"
  local tcl=$d/analysis.tcl
  sed -e "s|@TOP@|$t|g" -e "s|@PERIOD@|$PERIOD|g" \
      -e "s|@UNC@|${UNC_NS:-0.05}|g" -e "s|@UNC_HOLD@|${UNC_HOLD_NS:-0.03}|g" \
      -e "s|@IO@|${IN_DELAY:-0.02}|g" -e "s|@IO_MIN@|${IO_MIN:-}|g" \
      "$IF_DIR/lib/analysis.tcl" > "$tcl"
  [ -s "$tcl" ] || { log "analysis tcl not generated"; return 1; }
  return 0
}

# ---- dry-run 计划打印 ------------------------------------------------------------
print_plan(){
  local n=0 s b t
  log "==== ip_synth plan (dry-run) ===="
  log "stage=$STAGE effort=$EFFORT_Q(dc:$EFF_DC) period=$PERIOD sram_view=$SRAM_VIEW vt=$DC_USE_VT"
  log "run-tag=$RUN_TAG jobs=$JOBS timeout=${TIMEOUT_MIN}min out=$OUT"
  log "budget=${BUDGET_SPEC:-12h} 分片: blk=${BUDGET_BLK}min asm=${BUDGET_ASM}min ana=${BUDGET_ANA}min"
  log "SDC: sel=${SDC_SEL:-<none>} src=${SDC_SRC:-?} stage_rule=${SDC_SRC_STAGE:-?}"
  log "  sdc_block=${IP_SDC_SHA_BLOCK:-none} sdc_signoff=${IP_SDC_SHA_SIGNOFF:-none} sdc_topgen=${IP_SDC_SHA_TOPGEN:-none}"
  log "sdc-review: reviewed=${SDC_REVIEWED:-0} status=${SDC_REVIEW_STATUS:-?}"
  log "inputs: rtl_fp=${IP_RTL_FP:0:16} git_rtl=${IP_GIT_REV:0:12} filelist=${IP_FL_SHA} sdc=${IP_SDC_SHA:0:16}"
  log "rroot=$RROOT agent=$AGENT_TAG"
  log "blocks:"
  for s in "${PLAN_ROWS[@]}"; do
    n=$((n+1))
    b=${s%%:*}; rest=${s#*:}
    t=${rest%%	*}
    act=${rest##*	}
    log "  [${n}] $b:$t action=$act"
  done
  log "waves:"
  for s in "${PLAN_WAVES[@]}"; do
    log "  $s"
  done
  log "layout:"
  log "  $OUT/"
  log "    blocks/w<N>/          每波 dc_synth 产物(ddc/netlist/report/run.log)"
  log "    analysis/<blk>/       analysis 阶段产物(early-tcl 报告作业)"
  log "    cache/<key>.json      指纹缓存条目(命中即跳过提交)"
  log "    state.json             恢复状态(每块每 stage 的状态/产物/耗时)"
  log "    summary.json|md        本 stage 的运行汇总"
  log "    sdc-impact.{json,md}  RTL→SDC 复核(--base)"
  log "    coverage.{json,md}    timing coverage + waiver 门控"
  log "    checklist.{json,md}   signoff checklist 结果"
  log "    sdc_check.json        SDC 完整性(远端报告归一)"
}