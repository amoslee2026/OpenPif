# =============================================================================
# lib/env.sh — ipflow 共享环境:日志/校验/指纹原语/路径
# 由 ip_synth.sh source(不单独执行);依赖调用方已设 ROOT、IF_DIR。
#
# 规则:
#   - 无硬编码内网标识:远端节点/根一律来自 DC_HOST/EDA_NODE/DC_RROOT/EDA_WORKROOT;
#   - 指纹只依赖本地可读输入:rtl_fingerprint.sh、gen_filelist.py、git rev-parse、sdc 文件;
#   - dry-run 全离线:本文件不得出现 ssh/bsub/rsync。
# =============================================================================

# 本地环境真值（可选）：提供 EDA_* / 工作根，不属于公开面。
if [ -f "$ROOT/.env.openpif" ]; then
  set -a; . "$ROOT/.env.openpif"; set +a
fi
: "${EDA_PROJ_DIR:=$(basename "$ROOT")}"
: "${EDA_WORKROOT:=${EDA_RROOT_BASE%/*}}"
export EDA_PROJ_DIR EDA_WORKROOT

log(){ printf '[ipflow] %s\n' "$*" >&2; }
die(){ log "FAIL: $*"; exit "${RC:-2}"; }

IPFLOW_BLOCK_TSV=${IPFLOW_BLOCK_TSV:-utils/synth/blocks.tsv}
IPFLOW_GEN_FILELIST=${IPFLOW_GEN_FILELIST:-utils/synth/gen_filelist.py}

# ---- 校验原语 ---------------------------------------------------------------
is_uint(){ case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
is_posfloat(){
  case "${1:-}" in
    ''|*[!0-9.]*|.[!0-9]*) return 1 ;;
  esac
  case "${1:-}" in
    .*) return 1 ;;   # 不能以前导点开头
  esac
  awk -v v="$1" 'BEGIN{exit (v+0 > 0 ? 0 : 1)}'
}
is_tag(){ case "${1:-}" in ''|*[!A-Za-z0-9_.-]*) return 1 ;; *) return 0 ;; esac; }

# ---- 指纹原语(全部本地,离线可用)--------------------------------------------
sha_file(){ # <file> → sha256 全值(不存在 ⇒ 空)
  local f=${1:-}
  [ -f "$f" ] || { printf ''; return 0; }
  sha256sum "$f" | awk '{print $1}'
}
sha_file16(){
  local s; s=$(sha_file "$1")
  [ -n "$s" ] && printf '%s' "${s:0:16}" || printf 'none'
}
ip_rtl_fp(){ # rtl/ 全树指纹(唯一口径:utils/rtl_fingerprint.sh);失败 ⇒ unknown
  local fp; fp=$(bash utils/rtl_fingerprint.sh 2>/dev/null | head -1 || true)
  [ -n "${fp:-}" ] || fp=unknown
  printf '%s' "$fp"
}
ip_git_rev(){ # rtl 子树的 git rev(tree oid);非 git 树 ⇒ unknown
  local r; r=$(git -C "$ROOT" rev-parse HEAD:rtl 2>/dev/null || true)
  [ -n "${r:-}" ] || r=unknown
  printf '%s' "$r"
}
# 文件表快照(与 dc_synth 相同调用:同一 top/view ⇒ 同一 sha 口径)
ip_make_filelist(){
  local out=$1
  python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop \
      --out "$out/filelist.f" --snapshot "$out/filelist.snapshot.f" >/dev/null 2>&1 \
    || { log "WARN: gen_filelist failed(指纹 filelist 标 unknown)"; return 1; }
  return 0
}

# ---- 远端根 / agent 标识 ----------------------------------------------------
# RROOT:显式 DC_RROOT 优先;否则相对根(pd/designs/ipflow-<tag>)交给 dc_synth 以远端
# $HOME 展开 —— 与 dc_synth 自身缺省同规则,避免依赖 EDA_WORKROOT 是否在本 shell。
ip_resolve_rroot(){
  # dc_synth 默认根落 $HOME 池会被 /home 满盘护栏拒绝 ⇒ 与 synth_flow 同规则:
  # DC_RROOT 显式优先,否则 ${EDA_WORKROOT}/${EDA_PROJ_DIR}/pd/designs/ipflow-<tag>;
  # 无 EDA_WORKROOT 时退回相对根(交给 dc_synth 以远端 $HOME 展开)。
  if [ -n "${DC_RROOT:-}" ]; then
    RROOT="$DC_RROOT"
  elif [ -n "${EDA_RROOT_BASE:-}" ]; then
    RROOT="${EDA_RROOT_BASE}/pd/designs/ipflow-${RUN_TAG}"
  elif [ -n "${EDA_WORKROOT:-}" ] && [ -n "${EDA_PROJ_DIR:-}" ]; then
    RROOT="${EDA_WORKROOT}/${EDA_PROJ_DIR}/pd/designs/ipflow-${RUN_TAG}"
  else
    RROOT="pd/designs/ipflow-${RUN_TAG}"
  fi
  AGENT_TAG="${AGENT_TAG:-IpSynth}"
  is_tag "$AGENT_TAG" || { log "REFUSE: AGENT_TAG='$AGENT_TAG' 只允许 [A-Za-z0-9_.-]"; exit 2; }
}

# ---- 产物根归一 --------------------------------------------------------------
ip_resolve_out(){
  OUT=${OUT:-logs/synth/ipflow/${RUN_TAG}}
  OUT=$(qy_path "$OUT" "logs/synth/ipflow/${RUN_TAG}") || die "invalid --out"
  mkdir -p "$OUT/blocks" "$OUT/cache" "$OUT/analysis"
}