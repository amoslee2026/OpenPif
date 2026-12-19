# dc_synth.sh — OPENPIF 全核/分块 DC 综合（远端节点 + LSF bsub）
#
# 加速手段（默认启用）：
#   1. set_host_options -max_cores N            DC 内部多核（默认按规模自适应：≤20k→2、≤100k→4、>100k→8；
#                                              DC_MC_FORCE=<1..8> 强制，N=/DC_MC= 显式给值即关闭自适应）
#   2. compile_ultra -no_autoungroup            保层次、缩短优化、便于定位
#   3. SRAM 黑盒                               每个阵列整体 (* blackbox *)（I-71），
#                                              宏面积/时序按 sram_inventory.json 单列
#   4. link/compile/incr 三阶段分离             link+check 分钟级回答「可综合性」
#   5. 增量综合                                 复用 netlist/<top>.ddc 做 -incremental
#   6. 分块并行（--stage blocks --blocks ...） 每块独立 bsub job 并行，边界未约束
#   7. analyze 缓存                             同一 WORK 库，避免重复 elaborate 重建
#
# 用法
#   AGENT_TAG=<Agent> bash utils/dc_synth.sh --stage link
#   AGENT_TAG=<Agent> bash utils/dc_synth.sh --stage link --sram-view blackbox  # 阵列整体黑盒（I-71）
#   默认 flop：保留 rtl/mem wrapper 壳层（壳内 openpif_sram_model 由 stub 黑盒）
#   AGENT_TAG=<Agent> bash utils/dc_synth.sh --stage compile [--period 0.667]   # 须 ALLOW_FULL_CORE=1
#   AGENT_TAG=<Agent> bash utils/dc_synth.sh --stage incr [--seed-ddc <ddc>]
#   AGENT_TAG=<Agent> bash utils/dc_synth.sh --stage incr_ddc --seed-ddc <ddc>
#   AGENT_TAG=<Agent> bash utils/dc_synth.sh --stage blocks --blocks "frontend:openpif_fetch_top rename:openpif_rename_top lsu:openpif_lsu ..." [--out <dir>]
#   AGENT_TAG=<Agent> bash utils/dc_synth.sh --stage hier --blocks "frontend:openpif_fetch_top l2:openpif_l2_top ..."   # TS-18 分层综合
#   AGENT_TAG=<Agent> bash utils/dc_synth.sh --stage all --out logs/synth/run-<ts>
#   bash utils/dc_synth.sh -h        # 只看用法：不取槽位、不读 AGENT_TAG、不 ssh
#
# 选项（值缺失 ⇒ exit 2）：
#   --stage link|compile|incr|incr_ddc|hier|blocks|all   (默认 link)
#   --blocks "<dir>:<top> ..."   --top <module>   --period <ns>   --out <dir>
#   --extra-tcl <tcl>            --early-tcl <tcl>   --seed-ddc <ddc>
#   --exclude-dir <rtl子目录>     --exclude-file <repo相对路径>
#   --sdc <sdc>                  --view 0|1          --sram-view flop|blackbox
#   --early-tcl 与 --sdc 互斥（early 脚本会自行 exit，user.sdc 永远不会被 source）
#
# 环境旋钮：AGENT_TAG(必填) DC_RROOT/N/MEM/DC_MC/DC_MC_FORCE/QUEUE/PERIOD EFFORT=full|fast|medium|low
#   UNC_NS/UNC_HOLD_NS IN_DELAY/OUT_DELAY/IO_MIN SRAM_VIEW VIEW DC_USE_VT DC_DB/DC_MIN_DB
#   RUN_TAG/BLK_MODE=link|compile DC_DRY/DC_SNAPSHOT/ALLOW_FULL_CORE DC_SLOTS/DC_STALE_SEC/
#   DC_DEAD_GRACE/DC_GATE_TIMEOUT/DC_GATE_ONLY/DC_GATE_HOLD DC_WALL/DEADLINE/DC_WATCHDOG_KILL
#   DC_LSF_EXTRA/DC_SKIP_IMPLSEL/DC_HIER_ALLOW_PARTIAL/DC_BU_ALLOW_PARTIAL
# --out 规则（与调用方 cwd 无关）：裸名/相对名 ⇒ $ROOT/temp/dc/<name>（`/`→`_`）；
#   仓库既有顶层目录（designs/ logs/ temp/ synth/ ...）按仓相对路径；绝对路径必须落在仓库内，否则 exit 2。
#
# 产物 $OUT/<wd>/{report,netlist,run.log} + $OUT/dc_qor.json；发布到
#   logs/synth/<stage>[-<RUN_TAG>]-<AGENT_TAG>-<ts>/（累积，不 --delete），并更新同名 .latest 软链。
# 退出码：0=成功 2=用法/参数 3=环境/提交失败 4=DC 失败或产物缺失 5=等槽位超时（I-504）
#         6=同名作业在飞 9=hier 缺块 10=hier 块未绑定 11=incr 缺 seed ddc 12=生成的 tcl 无效
# 规则：EDA 只在 远端节点，必须 bsub；不在登录节点直跑 dc_shell。
set -uo pipefail

# 本机环境下 BASH_SOURCE[0] 可能被宿主置为 "bash"，回退到 $0。
_dc_src="${BASH_SOURCE[0]}"
[ -f "$_dc_src" ] || _dc_src="$0"
[ -f "$_dc_src" ] || _dc_src="utils/dc_synth.sh"
# 仓根锚定 + 切到仓根（2026-12-02）：任何相对路径（--out、SNAPSHOT、utils/...）都只按仓根解释，
# 与调用方 cwd 无关；裸名产物路径再由 utils/paths.sh 的 qy_path 收进 temp/dc/。
ROOT=$(realpath -m "$(dirname "$_dc_src")/..")
cd "$ROOT" || exit 2
. "$ROOT/utils/paths.sh"
log(){ printf '[dc_synth] %s\n' "$*" >&2; }
usage(){ awk 'NR>1 && /^set -uo pipefail$/{exit} NR>1' "$0"; }
TS=$(date +%Y%m%d-%H%M%S); T0=$(date +%s)

# ---- 参数解析（2026-12-08 前置）：必须在树根卫生/槽位/AGENT_TAG/ssh/df 之前 ----------
# @spec-why 旧顺序是「取槽位 → 校验 AGENT_TAG → ssh → df → 生成文件表 → 解析参数」：
#   `-h` 在槽位被占时挂住（实测 timeout 124），`--period` 缺值时 set -u 报 unbound 并 exit 1，
#   任何用法错误都要先花掉一个槽位、多次 ssh 与一次文件表生成。现在先解析并做**本地可达**
#   的全部校验（枚举/数值/文件存在/互斥），只有通过才进入闸门与远端操作。
STAGE=link
BLOCKS=""
TOP=${TOP:-openpif_core_top}
PERIOD=${PERIOD:-0.400}
OUT=${OUT:-logs/synth/run-$TS}
EXTRA_TCL=""
EARLY_TCL=${EARLY_TCL:-}
SEED_DDC=${SEED_DDC:-}
GEN_EXCLUDE=${GEN_EXCLUDE:-}
GEN_EXCLUDE_FILES=${GEN_EXCLUDE_FILES:-}
GEN_EXTRA_FILES=${GEN_EXTRA_FILES:-}   # 逗号分隔 repo-relative 额外源（bottom-up wrapper；不进 rtl/）
SDC_FILE=${SDC_FILE:-}
VIEW=${VIEW:-0}
SRAM_VIEW=${SRAM_VIEW:-blackbox}   # 默认宏视图：阵列整体黑盒，避免 12.9 Mbit 按 flop 展开（runtime 主因）
_need_val(){ [ "${2:-0}" -ge 2 ] || { printf '[dc_synth] %s 需要取值（见 -h）\n' "$1" >&2; exit 2; }; }
while [ $# -gt 0 ]; do
  case "$1" in
    --stage)     _need_val "$1" $#; STAGE=$2; shift 2 ;;
    --blocks)    _need_val "$1" $#; BLOCKS=$2; shift 2 ;;
    --top)       _need_val "$1" $#; TOP=$2; shift 2 ;;
    --period)    _need_val "$1" $#; PERIOD=$2; shift 2 ;;
    --out)       _need_val "$1" $#; OUT=$2; shift 2 ;;
    --extra-tcl) _need_val "$1" $#; EXTRA_TCL=$2; shift 2 ;;
    --early-tcl) _need_val "$1" $#; EARLY_TCL=$2; shift 2 ;;
    --seed-ddc)  _need_val "$1" $#; SEED_DDC=$2; shift 2 ;;
    --exclude-dir)  _need_val "$1" $#; GEN_EXCLUDE=$2; shift 2 ;;
    --exclude-file) _need_val "$1" $#; GEN_EXCLUDE_FILES=$2; shift 2 ;;
    --sdc)       _need_val "$1" $#; SDC_FILE=$2; shift 2 ;;
    --view)      _need_val "$1" $#; VIEW=$2; shift 2 ;;
    --sram-view) _need_val "$1" $#; SRAM_VIEW=$2; shift 2 ;;
    -h|--help)   usage; exit 0 ;;
    *) printf '[dc_synth] unknown arg: %s（-h 看用法）\n' "$1" >&2; exit 2 ;;
  esac
done
# 本地可达的校验（fail-fast，不进闸门/不 ssh）：枚举、数值、文件存在、互斥组合。
case "$STAGE" in link|compile|incr|incr_ddc|hier|blocks|all) ;;
  *) log "bad --stage $STAGE（link|compile|incr|incr_ddc|hier|blocks|all）"; exit 2 ;; esac
case "$PERIOD" in ''|*[!0-9.]*) log "REFUSE: --period '$PERIOD' 不是数字（ns）"; exit 2 ;; esac
case "$VIEW" in 0|1) ;; *) log "REFUSE: --view '$VIEW' 只能是 0|1"; exit 2 ;; esac
case "$SRAM_VIEW" in flop|blackbox) ;; *) log "REFUSE: --sram-view '$SRAM_VIEW' 只能是 flop|blackbox"; exit 2 ;; esac
for _f in "${EXTRA_TCL:-}" "${EARLY_TCL:-}" "${SEED_DDC:-}" "${SDC_FILE:-}"; do
  [ -z "$_f" ] || [ -f "$_f" ] || { log "not found: $_f"; exit 2; }
done
# F5：--early-tcl 的脚本按约定自行 exit（bottom-up 顶层接管全流程），dc.tcl 里 user.sdc 的
# source 点在其后 ⇒ `--sdc` 永远不会执行、也不报错。同一轮只能选一条约束轨道。
if [ -n "$EARLY_TCL" ] && [ -n "$SDC_FILE" ]; then
  log "REFUSE: --early-tcl 与 --sdc 互斥（early 脚本自行 exit，user.sdc 永不 source）"
  exit 2
fi
# 提交者标识与编译强度也在这里校验：它们决定 LSF 作业名/远端路径/编译分支，无效值不该
# 先花掉一个 DC 槽位（旧顺序在取槽与 ssh 之后才验）。
AGENT_TAG=${AGENT_TAG:-}
case "$AGENT_TAG" in
  '') log "REJECT: AGENT_TAG 未设置（例：AGENT_TAG=TimingBlocks）"; exit 2 ;;
  *[!A-Za-z0-9_.-]*) log "REJECT: AGENT_TAG='$AGENT_TAG' 只允许 [A-Za-z0-9_.-]"; exit 2 ;;
esac
case "${EFFORT:-full}" in
  full|medium|fast|low) ;;
  *) log "REFUSE: EFFORT='$EFFORT'（full|medium|fast|low）"; exit 2 ;;
esac; case "${DC_AREA_OPT:-0}" in 0|1) ;; *) log "REFUSE: DC_AREA_OPT='$DC_AREA_OPT'（0|1）"; exit 2 ;; esac

# ---- 树根卫生（ST10 记录档：只报告不阻断）------------------------------------
# pre-commit 的 core.hooksPath 是相对路径，`wt/*` worktree 各自解析到 <wt>/scripts/git-hooks，
# 那里没有 hook ⇒ 从 worktree 跑时会绕开检测。裸名 --out 的污染源正是 worktree，
# 所以在唯一会按裸名写树根的入口补一次检查。
if [ -f "$ROOT/utils/check_root_clean.sh" ]; then
  _rc_out=$(bash "$ROOT/utils/check_root_clean.sh" --check 2>&1) || \
    printf '%s\n' "$_rc_out" | sed 's/^/[dc_synth] root: /' >&2
fi

# ---- 全局 DC 并发闸门（I-504，2026-11-29）--------------------------------
# 背景：7 个 agent 并发提交 DC 时站点 FlexLM 席位被打满，后提交的作业在 analyze 之后
# **静默等席位**（日志不动、CPU 冻结），最终 `LIM: unable to initialize ... shutting
# down forever` —— 谁的数都出不来。闸门与 dc_run.sh 共用同一槽位根，语义一致：
#   * dc_run.sh 已持槽时导出 DC_SLOT_HELD=1 ⇒ 本脚本不再取（避免自锁）；
#   * 直接调用 dc_synth 的路径在这里取一个槽位，退出时归还。
# 只用 mkdir（原子、无 fd 泄漏，见 dc_run.sh 头注释）；stale/死属主判定与 dc_run.sh **同语义**：
#   * 持槽方每 DC_SLOT_BEAT_S（默认 30 s）touch 一次 info ⇒ mtime 是「属主还在动」的证据；
#   * 回收条件 =（属主确证死亡 且 心跳停 ≥DC_DEAD_GRACE=120 s）或（心跳停 >DC_STALE_SEC）；
#   * 跨 pid namespace 时 `kill -0` 看不见活属主 ⇒ 只凭 pid 判死会抢走活槽位（dc_run.sh
#     2026-12-02 实测 I178 被抢），故 pid 判死必须叠加心跳陈旧。
# @spec-why 旧实现没有心跳：直调 dc_synth 的作业跑过 15 min 后 info.mtime 一直不变，任何后来者
#   都把它判 stale 并 mv 走 ⇒ 两个进程都以为自己持有 slot-N（并发超发，正是 I-504 要防的）。
DC_SLOT_ROOT="${DC_SLOT_ROOT:-$QY_DC_SLOT_ROOT}"   # 唯一出处 utils/paths.sh（与 dc_run.sh 同值）
DC_SLOTS="${DC_SLOTS:-2}"
DC_SLOT_BEAT_S=${DC_SLOT_BEAT_S:-30}
DC_STALE_SEC=${DC_STALE_SEC:-$(( ${DC_STALE_MIN:-15} * 60 ))}
DC_DEAD_GRACE=${DC_DEAD_GRACE:-120}
# DC_DRY=1 只生成 tcl/run.sh、不 bsub ⇒ 不占槽（否则 dry-run 会被别人的长作业堵住，2026-12-02 实测）
if [ "${DC_DRY:-0}" = "1" ]; then
  export DC_SLOT_HELD=1
  echo "[gate] DC_DRY=1 ⇒ 跳过槽位（不提交作业）"
fi
# 槽位心跳：持槽方存活期间刷新 info.mtime；属主消失后自己退出（不留下永不停歇的孤儿心跳）。
_slot_beat(){
  local d=$1 owner=$2
  ( while kill -0 "$owner" 2>/dev/null; do
      touch "$d/info" 2>/dev/null || exit 0
      sleep "$DC_SLOT_BEAT_S"
    done ) &
  DC_SLOT_HB=$!
}
_slot_release(){
  if [ -n "${DC_SLOT_HB:-}" ]; then
    kill "$DC_SLOT_HB" 2>/dev/null
    wait "$DC_SLOT_HB" 2>/dev/null   # 回收子进程，避免退出时打印 "Terminated" 噪声
  fi
  [ -n "${DC_SLOT_ID:-}" ] && mv "$DC_SLOT_ROOT/slot-$DC_SLOT_ID" \
      "$DC_SLOT_ROOT/slot-$DC_SLOT_ID.done.$(date +%s)" 2>/dev/null
  return 0
}
if [ "${DC_SLOT_HELD:-0}" != 1 ]; then
  mkdir -p "$DC_SLOT_ROOT"
  _gate_start=$(date +%s)
  _gate_timeout="${DC_GATE_TIMEOUT:-7200}"
  _owner_pid=${BASHPID:-$$}
  while :; do
    _got=0
    for _i in $(seq 1 "$DC_SLOTS"); do
      _d="$DC_SLOT_ROOT/slot-$_i"
      if mkdir "$_d" 2>/dev/null; then
        printf '%s\n%s\n%s\n' "dc_synth${AGENT_TAG:+:$AGENT_TAG}" "$_owner_pid" "$(date -Iseconds)" > "$_d/info"
        _got=$_i; break
      fi
      _info="$_d/info"
      [ -f "$_info" ] || continue
      _pid=$(sed -n 2p "$_info" 2>/dev/null)
      _age=$(( $(date +%s) - $(stat -c %Y "$_info" 2>/dev/null || echo 0) ))
      _dead=1
      if [ -n "$_pid" ]; then
        case "$_pid" in
          ''|*[!0-9]*) _dead=1 ;;
          *) if ps -p "$_pid" >/dev/null 2>&1 || kill -0 "$_pid" 2>/dev/null \
                || pgrep -P "$_pid" >/dev/null 2>&1; then _dead=0; fi ;;
        esac
      fi
      if { [ "$_dead" = 1 ] && [ "$_age" -ge "$DC_DEAD_GRACE" ]; } || [ "$_age" -gt "$DC_STALE_SEC" ]; then
        echo "[gate] STEAL slot-$_i owner=$(sed -n 1p "$_info" 2>/dev/null) pid=${_pid:-?} age=${_age}s dead=$_dead"
        mv "$_d" "$_d.stale.$(date +%s)" 2>/dev/null
        if mkdir "$_d" 2>/dev/null; then
          printf '%s\n%s\n%s\n' "dc_synth${AGENT_TAG:+:$AGENT_TAG}" "$_owner_pid" "$(date -Iseconds)" > "$_d/info"
          _got=$_i; break
        fi
      fi
    done
    if [ "$_got" != 0 ]; then
      export DC_SLOT_HELD=1 DC_SLOT_ID="$_got"
      _slot_beat "$DC_SLOT_ROOT/slot-$_got" "$_owner_pid"
      trap '_slot_release' EXIT
      echo "[gate] DC 槽位 slot-$_got 已取得（agent=${AGENT_TAG:-?} beat=${DC_SLOT_BEAT_S}s）"
      # 诊断/自检口：只取槽并保持 N 秒后归还（验证「活属主不会被抢」用，不提交作业）。
      if [ "${DC_GATE_ONLY:-0}" = 1 ]; then
        echo "[gate] DC_GATE_ONLY=1 ⇒ 持槽 ${DC_GATE_HOLD:-10}s 后退出"
        sleep "${DC_GATE_HOLD:-10}"
        exit 0
      fi
      break
    fi
    _waited=$(( $(date +%s) - _gate_start ))
    if [ "$_waited" -gt "$_gate_timeout" ]; then
      echo "[gate] FATAL: 等 DC 槽位超过 ${_gate_timeout}s（${DC_SLOTS} 槽全被占）——拒绝在席位饥饿下提交（I-504）" >&2
      exit 5
    fi
    [ $(( _waited % 300 )) -lt 20 ] && echo "[gate] 等槽位… 已等 ${_waited}s（${DC_SLOTS} 槽）"
    sleep 20
  done
fi

# EDA 路径 / module / 许可键的唯一来源（AGENTS.md §7 第 11 条）；缺失时保留本脚本旧缺省。
# 必须在下面 REMOTE_HOME 用 ssh 解析**之前** source：本文件里的 REMOTE_HOME 是未展开的 `~`。
if [ -f "$ROOT/config/eda_tools.sh" ]; then
  . "$ROOT/config/eda_tools.sh"
fi

HOST=${DC_HOST:-${EDA_NODE:-远端节点}}
# 核数（2026-12-07 规模自适应）：≤20k cells→2、≤100k→4、>100k→8。
# @spec-why 旧默认一律 8 slot：<=10k cells 的块实测只吃到 ~1.6 核（McTest mc-s2，job 605426），
#   白白占掉 8 个 slot，把站点席位（DC_SLOTS=2）挤死。核数只影响并行度，不影响逐位 QoR。
# 覆盖顺序：DC_MC_FORCE=<1..8> 强制；N=/DC_MC= 显式给值视为人工口径 ⇒ 整体关闭自动；
#   DC_CELLS_HINT=<n> 直接指定 cell 数（无历史产物的新块）。
_N_USER=${N:-}
_DCM_USER=${DC_MC:-}
N=${N:-8}
# 多核默认开（2026-12-01）：DC_MC 默认等于 slot 数；DC_MC=0 显式关闭
DC_MC=${DC_MC:-$N}
export DC_MC
MEM=${MEM:-24000}
MEM_BASE=$MEM
# 多核时按核数放大内存申请（2026-12-01）：1 核全核峰值已 48.6 GB；8 核需更高。
# 规则：DC_MC>1 ⇒ MEM = max(MEM, DC_MC*8000, 48000)，避免默认配方在全核上 OOM 白烧数小时。
# 单 design 并行硬上限 = 8 核（2026-12-01 实测：OPT-1500 "maximum of 8 cores"，16 核与 8 核同速）
if [ "${DC_MC:-0}" -gt 8 ] 2>/dev/null; then
  echo "[dc_synth] DC_MC=$DC_MC 超过单 design 上限 8 ⇒ 钳到 8（>8 无收益，只多占内存）" >&2
  DC_MC=8; export DC_MC
fi
# MEM 始终从 MEM_BASE 起算（块级改核数时复用，避免 8 核的 64 GB 被 2 核块继承）
mem_for_cores(){ # <cores>：设置 MEM
  MEM=$MEM_BASE
  [ "${1:-0}" -gt 1 ] 2>/dev/null || return 0
  local _need=$(( $1 * 8000 )); [ "$_need" -lt 48000 ] && _need=48000
  [ "$MEM" -lt "$_need" ] && MEM=$_need
  return 0
}
mem_for_cores "$DC_MC"
[ "$MEM" != "$MEM_BASE" ] && echo "[dc_synth] MEM 从 $MEM_BASE 抬到 $MEM（DC_MC=$DC_MC）" >&2
AUTO_CORES=1   # 0 = 人工口径（N/DC_MC 显式给值，或 DC_MC_FORCE=0）
if [ -n "$_N_USER" ] || [ -n "$_DCM_USER" ]; then
  AUTO_CORES=0
  echo "[dc_synth] N/DC_MC 显式给值 ⇒ 关闭规模自适应核数（N=$N DC_MC=$DC_MC）" >&2
fi
case "${DC_MC_FORCE:-}" in
  '') ;;
  0)  AUTO_CORES=0; echo "[dc_synth] DC_MC_FORCE=0 ⇒ 关闭规模自适应核数（沿用 N=$N DC_MC=$DC_MC）" >&2 ;;
  *[!0-9]*) echo "[dc_synth] DC_MC_FORCE=$DC_MC_FORCE 非数字 ⇒ 忽略" >&2 ;;
  *)  AUTO_CORES=0; DC_MC=$DC_MC_FORCE
      [ "$DC_MC" -gt 8 ] && { echo "[dc_synth] DC_MC_FORCE>8 ⇒ 钳到 8" >&2; DC_MC=8; }
      N=$DC_MC; export DC_MC; mem_for_cores "$DC_MC"
      echo "[dc_synth] DC_MC_FORCE=$DC_MC_FORCE ⇒ N=$N DC_MC=$DC_MC MEM=$MEM" >&2 ;;
esac
QUEUE=${QUEUE:-rhel8}
PERIOD=${PERIOD:-0.400}   # 2026-12-03 用户裁定目标 2.5 GHz；历史 1.5 GHz 证据请显式 --period 0.667
# 时钟不确定度（ns）：默认 50 ps 以保持既有 gap 表可比；2.5 GHz 敏感性探针可用 UNC_NS=0.035。
# setup/hold 必须**分开**（签核 A 口径 tt = 0.050/0.030）：一刀切把 hold 也设成 50 ps
# 会系统性多插 hold buffer，且与 PT 用 A 复算的结果不可比（constraints-settings F6）。
UNC_NS=${UNC_NS:-0.05}
UNC_HOLD_NS=${UNC_HOLD_NS:-0.03}
case "$UNC_NS" in ''|*[!0-9.]*) log "REFUSE: UNC_NS='$UNC_NS' 不是数字"; exit 2 ;; esac
case "$UNC_HOLD_NS" in ''|*[!0-9.]*) log "REFUSE: UNC_HOLD_NS='$UNC_HOLD_NS' 不是数字"; exit 2 ;; esac
# IO 的 min 侧延迟（ns）：默认 1.25% period（与签核 A/B 的 min=5 ps 同比例）。旧实现只下
# max ⇒ DC 把同一个大值当 min 用 ⇒ IO hold 被凭空收紧、且 hold 侧没有独立旋钮。
IO_MIN=${IO_MIN:-$(awk -v p="$PERIOD" 'BEGIN{printf "%.4f", p*0.0125}')}
case "$IO_MIN" in ''|*[!0-9.]*) log "REFUSE: IO_MIN='$IO_MIN' 不是数字"; exit 2 ;; esac
PROGRESS_TIMEOUT=${PROGRESS_TIMEOUT:-7200}   # 30min -> 2h：DC 长 stage（Ultra High mapping）本来就不打日志
# 默认只告警不 kill（I-253/ST10）：误杀代价是小时级 DC 重跑，漏杀只多占一个槽位。
# 需要自动 kill 时显式 `DC_WATCHDOG_KILL=1`；作业已出队（bkill 无对象）时仍会清账。
DC_WATCHDOG_KILL=${DC_WATCHDOG_KILL:-1}   # 1=有证据才杀（见下）；0=只告警
WD_STUCK_N=${WD_STUCK_N:-6}               # 连续 N 次采样 CPU 不增且 run.log 不动才判真挂死
WD_ALERTS=${WD_ALERTS:-}   # wait_jobs_watch 内累积告警行，收尾统一落盘
# 时序平台检测（2026-12-10）：关键路径不收敛时 DC 会反复迭代，收益趋零但 wall/CPU 继续涨。
# 判据：某作业 wall ≥ DC_PLATEAU_MIN 且最近 DC_PLATEAU_WIN 秒内 WNS 改善 < DC_PLATEAU_PS，
# 即判定“平台/结构性问题”，直接 bkill 并落 RTL 修复工单（rtl_fix_tickets.tsv），
# 交由 RTL 改设计，而不是继续空转。DC_PLATEAU_KILL=0 时只告警不杀。
DC_PLATEAU_ENABLE=${DC_PLATEAU_ENABLE:-1}
DC_PLATEAU_MIN=${DC_PLATEAU_MIN:-1800}    # 30min 起判：高 logic level 的锥越早止损越好
DC_PLATEAU_WIN=${DC_PLATEAU_WIN:-600}     # 10min 窗口无改善（更敏感）
DC_PLATEAU_PS=${DC_PLATEAU_PS:-5}         # 窗口内改善 < 5 ps 即判平台（用户裁定：5ps 级改善无意义）
DC_PLATEAU_KILL=${DC_PLATEAU_KILL:-1}
# 结束判定（2026-12-07 修）：LSF 记录查不到（bjobs 与 bjobs -a 都空）时，必须连续
# WAIT_EMPTY_N 次、每次间隔 WAIT_EMPTY_SLEEP 秒，且 run.sh 的存活标记已消失，才认作结束。
WAIT_EMPTY_N=${WAIT_EMPTY_N:-3}
WAIT_EMPTY_SLEEP=${WAIT_EMPTY_SLEEP:-15}
DEADLINE=${DEADLINE:-14400}                 # 2h -> 4h：lsu/issue 量级正常 2h+
# STAGE/BLOCKS/TOP/PERIOD/OUT/EXTRA_TCL/EARLY_TCL/SEED_DDC/GEN_EXCLUDE*/SDC_FILE/VIEW/
# SRAM_VIEW 的默认值在文件头的参数解析段设置（2026-12-08 前置解析）。
# latest/ 不再由本脚本写：只发布到 logs/synth/<stage>[-<tag>]-<agent>-<ts>/（显式 LATEST= 可覆盖）。
LATEST=""
# 提交者标识：用于 LSF 作业名与登记表（同账号下唯一能区分 subagent 的手段）。
# 空值/非法字符的拒绝已在文件头的参数校验段完成（见 "AGENT_TAG 未设置"）。
# 远端根按提交者隔离（I-257）：共用 src/ 时谁后 rsync 就改掉所有在飞作业下一次 analyze
# 的源码（实测 Blk05 的 flat agu 取到了 CanonData2 的 canonical 版）。默认私有。
RROOT=${DC_RROOT:-pd/designs/openpif_synth_${AGENT_TAG}}
# RTL 宏注入（A/B 用）：SYN_DEFINES="IBUF_BYPASS=1 FTQ_FLOW_REG=1" ⇒ analyze -define
SYN_DEFINES=${SYN_DEFINES:-}
# 仿真专用块（`ifndef SYNTHESIS` 的 initial/final/$error/断言）不得进 DC：
#   综合始终追加 SYNTHESIS；用户宏保留在后（A/B 注入用）。
case " $SYN_DEFINES " in *" SYNTHESIS "*) ;; *) SYN_DEFINES="SYNTHESIS${SYN_DEFINES:+ $SYN_DEFINES}";; esac
SYN_DEFINES_TCLLIST=$SYN_DEFINES
REMOTE_HOME=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" 'echo $HOME' 2>/dev/null || true)
[ -z "$REMOTE_HOME" ] && { echo "[dc_synth] cannot resolve remote HOME" >&2; exit 3; }
case "$RROOT" in /*) RABS=$RROOT ;; *) RABS=$REMOTE_HOME/$RROOT ;; esac
# @spec-why 默认根在 $HOME 下，而 远端节点的 /home（共享池 9.5 TB）已 100% 满：
#   写盘阻塞（ENOSPC 重试）会让 dc_shell 挂着不退出，LSF 里表现为"跑 18 h、run.log mtime 停滞"。
#   2026-11-28 实测 12 笔作业因此挂死（I-418/I-432）。落盘根必须显式指到 ${EDA_WORKROOT} 挂载根（2.4 TB 可用）；
#   确需写 $HOME 时用 DC_ALLOW_HOME_ROOT=1 显式放行（只在确认池已腾空时用）。
if [ "${DC_ALLOW_HOME_ROOT:-0}" != "1" ]; then
  case "$RABS" in
    */home/*|/home/*)
      echo "[dc_synth] REFUSE: 落盘根 $RABS 在 /home 下（该池 100% 满，会 ENOSPC 挂死）。" >&2
      echo "           改用 DC_RROOT=${EDA_WORKROOT:-$HOME/eda/<EDA_USER>}/${EDA_PROJ_DIR:?set EDA_PROJ_DIR}/pd/designs/<dir>；" >&2
      echo "           确需写 \$HOME 时显式 DC_ALLOW_HOME_ROOT=1。" >&2
      exit 4 ;;
  esac
fi
# 远端探针脚本（判活 / 规模历史）：提交与等待共用同一份安装（ensure_helpers）。
#   lsf_probe.sh  —— 作业状态 + 存活标记 + run.log 时代（wait 侧唯一状态来源）
#   cells_probe.sh — 同账号历史 DC 产物里的 cells（工作树里 logs/ 被 gitignore，拿不到历史）
REMOTE_BIN=$RABS/bin
REMOTE_PROBE=$REMOTE_BIN/lsf_probe.sh
REMOTE_CELLS=$REMOTE_BIN/cells_probe.sh
DC_DB_REMOTE=${DC_DB_REMOTE:-/pdk/vippdk/tsmc/TSMCN6/N6/tcbn06_bwph240l8p57cpd_base_svt_100a/0F45001_20201215/tcbn06_bwph240l8p57cpd_base_svt_100a_ccs/TSMCHOME/digital/Front_End/timing_power_noise/CCS/tcbn06_bwph240l8p57cpd_base_svt_100a/tcbn06_bwph240l8p57cpd_base_svttt_0p75v_25c_typical_ccs.db}
# EXTRA_TCL/EARLY_TCL/SEED_DDC/GEN_EXCLUDE/GEN_EXCLUDE_FILES/SDC_FILE 见文件头参数解析段。
# DC 后端：offline（$EDA_TOOLS/dc，site toolchain = **只覆盖本体**）或 stock（站点 FlexLM）。
# @spec-why 判据从「远端节点 有没有 127.0.0.1:27000 监听」改成「site launcher 是否可执行」：
#   该端口只是到 lic-a:27000 的 ssh 隧道，与 offline 能否启动无关。实测
#   （tool notes (not published) §2/§3）无监听时本体 compile_ultra 照样出真 N6 网表
#   （659 cells / area 85.240082，与 stock 逐位一致）；只有 `-gate_clock` / `-retime` /
#   `-scan` / `set_host_options -max_cores` / `report_power` / `-incremental` 这批
#   `[SITE-LIC]` 特性才需要站点 FlexLM，缺了就是 SEC-12 + 未映射 GTECH（area 0）。
#   按端口回退会把「能跑」的场景白白降级成 stock 版本（QoR 不可比）。
DC_BACKEND=${DC_BACKEND:-offline}
DC_MODULE=${DC_MODULE:-${EDA_DC_MODULE:-dc/V-2023.12-SP5}}
if [ "$DC_BACKEND" = "offline" ]; then
  DC_LAUNCHER_REMOTE=$REMOTE_HOME/${EDA_DC_LOCAL_LAUNCHER_REL:-edatools/dc/run_dc_local.sh}
  if ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" "test -x '$DC_LAUNCHER_REMOTE'" >/dev/null 2>&1; then
    # 端口探测降级为提示（v2 离线全通过，不再依赖端口/license）。
    if ! ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" 'ss -ltn 2>/dev/null | grep -qE "127.0.0.1:27000|\[::1\]:27000"' >/dev/null 2>&1; then
      log "note: $HOST 无 127.0.0.1:27000 监听（正常；v2 offline 离线即可用，见 tool notes (not published)）"
    fi
    # v2 offline（common_shell_exec md5 50308e91… + 本地化 tmax64）已离线满足条件
    #   -gate_clock / -retime / -scan / -max_cores / report_power / -incremental，
    #   结果与站点 FlexLM 逐位相同 ⇒ **默认不注入站点 license**（避免作业期依赖外站）。
    #   需要与站点基线做回归时显式 DC_USE_SITE_LICENSE=1。
    if [ "${DC_USE_SITE_LICENSE:-0}" = 1 ]; then
      DC_LICENSE=${DC_LICENSE:-${EDA_DC_SITE_LICENSE:-27000@${EDA_LIC_SERVER:-lic-a}:2700@${EDA_LIC_SERVER2:-lic-b}:2700@${EDA_LIC_SERVER3:-lic-c}}}
      export DC_LICENSE
      log "backend=site launcher=$DC_LAUNCHER_REMOTE (site license opt-in: DC_LICENSE=$DC_LICENSE)"
    else
      log "backend=site launcher=$DC_LAUNCHER_REMOTE (offline v2: 6 advanced features unlocked, no site license)"
    fi
  else
    log "site launcher 缺失或不可执行（$HOST:$DC_LAUNCHER_REMOTE）-> fallback to stock（DC_MODULE=$DC_MODULE）"
    DC_BACKEND=stock
  fi
fi
# 综合强度：full = compile_ultra（QoR 用）；medium = classic compile（仓内口径）；
# fast/low 只为「可综合 + 出网表」（交付判据 SC-1-10 只要求 0 error + netlist）。
# 取值合法性已在文件头参数校验段拒绝（EFFORT=bogus ⇒ exit 2）。
EFFORT=${EFFORT:-full}; DC_AREA_OPT=${DC_AREA_OPT:-0}; AREA_OPT=$DC_AREA_OPT
#   full   = compile_ultra（QoR 用）
#   medium = classic compile -map_effort medium（仓内口径，utils/synth/synth_flow.sh:medium）
#   fast/low = 同上但只求可综合 + 出网表（fast 走 offline 后端会 DC internal error ⇒ 自动转 stock）
case "${EFFORT}" in fast|medium|low) _EFFORT_CLASSIC=1 ;; *) _EFFORT_CLASSIC=0 ;; esac
# I-DC-LOW-CRASH（2026-12-05）：offline 后端在 `compile -map_effort medium`
#   （EFFORT=low|fast）路径上会 DC internal error（tool notes (not published)；
#   stock 同配置 rc=0）⇒ 该组合强制改 stock。full/compile_ultra 不受影响，仍默认 offline。
case "${EFFORT}" in
  low|fast)
    if [ "$DC_BACKEND" = offline ]; then
      log "EFFORT=$EFFORT + DC_BACKEND=offline ⇒ 已知 DC internal error（dc-low-crash-20261205.md），自动改 stock"
      DC_BACKEND=stock
    fi ;;
esac
# P3：附加编译选项（如 -retime / -gate_clock / -scan），默认空；用到时会在 provenance 里记录。
# 语义约束（kb-synopsys Q3，V-2023.12 man + DCUG/PCUG）：
#   * -gate_clock 的前提是 set_clock_gating_style（缺省 latch）+ Power-Optimization license
#     + 目标库有可用 ICG/latch；-no_autoungroup **不是**门控前提。
#   * -scan 只是 "test-ready compile"（把 FF 换成带 test 逻辑的 FF）；真正串链要
#     `insert_dft`，且必须**先** compile 再 insert_dft（它从 target_library 选 scan cell）。
#     本脚本**不**调用 insert_dft ⇒ 带 -scan 的网表不是 ATPG 可用的；需要 DFT 时须在
#     DC_EXTRA_OPTS 里加 -scan 之后手工接 `insert_dft` + `compile_ultra -incremental -scan`。
DC_EXTRA_OPTS=${DC_EXTRA_OPTS:-}
# 多核只对 compile_ultra 有效（DC Expert 的 `compile` 官方不支持多核）⇒ fast 档会白等并行
if [ "${EFFORT}" = "fast" ] && [ "${DC_MC:-0}" != "0" ]; then
  log "WARN: EFFORT=fast 走 DC Expert 的 compile，官方不支持多核（DC_MC=$DC_MC 不会生效）；要并行请用 EFFORT=full"
fi
# DC_DRY=1：只生成 dc.tcl/run.sh 并打印路径，不 bsub（无 slot 时校验分层/编译脚本用）。
DRY=${DC_DRY:-0}
# RUN_TAG：给 compile 的远端工作目录加后缀（run/top_compile_<tag>），
# 让 fast/ultra 两份 compile 可并行而不互相覆盖 report/netlist。
RUN_TAG=${RUN_TAG:-}
# ⚠️ 共享远端根的污染风险（2026-12-01 实测，I-257 复发）：所有作业都 rsync 到 $RABS/src，
# 后提交的 rsync 会覆盖在飞作业的 RTL ⇒ 网表可能是别人的树。并行期务必用私有根。
case "${DC_RROOT:-}" in
  *"/dcblk"|*"/dcblk/")
    log "WARN: DC_RROOT=$DC_RROOT 是共享默认根；并行 agent 会互相覆盖 src。"
    log "     建议 DC_RROOT=/project/<pool>/<user>/OpenPif/pd/designs/<your-agent-or-tag>"
    log "     自检：网表里新增寄存器命中数应等于预期；为 0 即判测错树。"
    ;;
esac

JOB_PREFIX=${JOB_PREFIX:-openpif}
# P4：块级基线登记（utils/synth/blocks.tsv）——提交时打印「本次 vs 登记值」
print_block_baseline(){
  local f="$ROOT/utils/synth/blocks.tsv" spec b top base
  [ -f "$f" ] || return 0
  for spec in ${BLOCKS:-}; do
    b=${spec%%:*}; top=${spec#*:}
    # blocks.tsv 的第 4 列是 target_ghz（台账内约定），cells 在第 12 列（cells_estimate 同源）。
    base=$(awk -F'\t' -v t="$top" '!/^#/ && $2==t {c=($12==""?"-":$12); print $3" ns / "c" cells"}' "$f" 2>/dev/null | head -1)
    [ -n "${base:-}" ] && log "BASELINE: $top registered=$base"
  done
}
# 远端探针安装（每进程一次）：判活用 lsf_probe.sh，规模历史用 cells_probe.sh。
ensure_helpers(){
  [ "${_helpers_ready:-0}" = 1 ] && return 0
  ssh "$HOST" "mkdir -p $REMOTE_BIN" >/dev/null 2>&1
  ssh "$HOST" "cat > $REMOTE_PROBE && chmod +x $REMOTE_PROBE" <<'PROBE'
#!/bin/bash
# lsf_probe.sh <jobid> <run_wd> —— 输出 OK|cls|stat|alive|rc_seen|log_mtime|max_cores|beat
#   cls=A 活动记录 / B bjobs -a 记录 / C 两条查询都空
#   alive=1：run.sh 的存活标记（.beat/.alive）还在（只做存在性判断，不比绝对时间）
#   rc_seen=1：run.log 尾部有 run.sh 写的 RC= 行
#   beat：.beat 的 mtime（0=不存在）；"是否前进"由调用侧跨探针比较，避免跨主机时钟差
j=$1; d=$2
source /eda_tools/bashrc_sample >/dev/null 2>&1
a=$(bjobs -noheader "$j" 2>/dev/null | awk 'NR==1{print $3}')
cls=A; st=${a:--}
if [ -z "$a" ]; then
  h=$(bjobs -a -noheader "$j" 2>/dev/null | awk '{print $3}' | tail -1)
  if [ -n "$h" ]; then cls=B; st=$h; else cls=C; st=-; fi
fi
alive=0; beat=0
# 只报事实（文件是否存在 / mtime），不判年龄：exec host 与登录节点时钟可差数分钟。
if [ -e "$d/.beat" ] || [ -e "$d/.alive" ]; then alive=1; fi
if [ -f "$d/.beat" ]; then beat=$(stat -c %Y "$d/.beat" 2>/dev/null || echo 0); fi
rc=0; mt=0; mc=-
log="$d/run.log"
if [ -f "$log" ]; then
  tail -c 4096 "$log" 2>/dev/null | grep -q '^RC=' && rc=1
  mt=$(stat -c %Y "$log" 2>/dev/null || echo 0)
  mc=$(grep -o 'max_cores=[0-9]*' "$log" 2>/dev/null | tail -1 | cut -d= -f2)
  [ -n "$mc" ] || mc=-
fi
printf 'OK|%s|%s|%s|%s|%s|%s|%s\n' "$cls" "$st" "$alive" "$rc" "${mt:-0}" "$mc" "${beat:-0}"
PROBE
  ssh "$HOST" "cat > $REMOTE_CELLS && chmod +x $REMOTE_CELLS" <<'CPROBE'
#!/bin/bash
# cells_probe.sh blk <bshort> | cells_probe.sh top
# 从同账号历史 DC 产物里取 cells（工作树 logs/ 被 gitignore，历史只在远端/远端节点 上）。
# 只用于**规模分档**（2/4/8 核），不参与 QoR；取最近一份 >0 的 report/area.rpt。
kind=$1; key=${2:-}
u=$USER
for root in ${EDA_WORKROOT:-$HOME/eda/${EDA_USER:-$u}}/pd/designs ${EDA_WORKROOT:-$HOME/eda/${EDA_USER:-$u}}/*/pd/designs "$HOME"/pd/designs; do
  for run in "$root"/*/run; do
    [ -d "$run" ] || continue
    if [ "$kind" = blk ]; then
      cand=$(ls -dt "$run"/blk_*_"$key" "$run"/blk_*_"${key}"_* 2>/dev/null | head -20)
    else
      cand=$(ls -dt "$run"/top_compile* "$run"/top_hier* "$run"/top_incr* 2>/dev/null | head -20)
    fi
    for d in $cand; do
      f=$d/report/area.rpt
      [ -f "$f" ] || continue
      # 顶层必须核对 Design 名（同一 root 下不同 design/阶段的 top_compile 报告会混在一起）
      if [ "$kind" != blk ] && [ -n "$key" ]; then
        awk -v k="$key" '/^Design[[:space:]]*:/{ if (index($0, k)) found=1 } END{exit !found}' "$f" || continue
      fi
      n=$(sed -n 's/^Number of cells:[[:space:]]*//p' "$f" 2>/dev/null | head -1)
      case "$n" in ''|0|*[!0-9]*) continue ;; esac
      echo "$n"; exit 0
    done
  done
done
exit 0
CPROBE
  _helpers_ready=1
  return 0
}
ensure_probe(){ ensure_helpers; }

# cells_estimate <top> [bshort]：推断该 design 的 cell 数（选核数用）。
# 提交前没有 DC 进程，`query_cells` 拿不到；按证据强度依次取：
#   DC_CELLS_HINT > 本地 logs/synth 历史产物 > 远端同账号历史 area.rpt > blocks.tsv 登记值。
# 返回空 = 未知（调用方保持旧默认 N=8，不猜）。
cells_estimate(){
  local top=$1 bs=${2:-} f v pat
  case "${DC_CELLS_HINT:-}" in
    ''|*[!0-9]*) ;;
    *) echo "$DC_CELLS_HINT"; return 0 ;;
  esac
  if [ -n "$bs" ]; then
    # a) 本地历史（从主 checkout 跑时 logs/ 在；worktree 里通常为空）
    for pat in "*/blk_*_${bs}/report/area.rpt" "*/blk_*_${bs}_*/report/area.rpt"; do
      while IFS= read -r f; do
        v=$(awk -F: '/^Number of cells:/{gsub(/[^0-9]/,"",$2); print $2+0; exit}' "$f" 2>/dev/null)
        case "${v:-}" in ''|0) v="" ;; esac
        [ -n "$v" ] && { echo "$v"; return 0; }
      done < <(find logs/synth -mindepth 4 -maxdepth 4 -path "$pat" \
                 -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -20 | cut -d' ' -f2-)
    done
    # b) 远端同账号历史（跨 worktree/agent 根；McTest 的 mc-s2 产物就在这）
    v=$(ensure_helpers >/dev/null 2>&1; ssh -n "$HOST" "$REMOTE_CELLS blk $bs" 2>/dev/null | head -1)
    case "${v:-}" in ''|0|*[!0-9]*) v="" ;; esac
    [ -n "$v" ] && { echo "$v"; return 0; }
  else
    # 顶层：最近一次 dc_qor.json 里同 top 的 cells（json 里 "top" 先于 "cells"）
    while IFS= read -r f; do
      v=$(awk -v T="\"$top\"" '
        /"top":/ { ok = (index($0, T) > 0); next }
        /"cells":/ && ok { gsub(/[^0-9]/, ""); if ($0 != "") { print $0 + 0; exit } }
      ' "$f" 2>/dev/null)
      case "${v:-}" in ''|0) v="" ;; esac
      [ -n "$v" ] && { echo "$v"; return 0; }
    done < <(find logs/synth -mindepth 2 -maxdepth 2 -name dc_qor.json \
               -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -40 | cut -d' ' -f2-)
    v=$(ensure_helpers >/dev/null 2>&1; ssh -n "$HOST" "$REMOTE_CELLS top $top" 2>/dev/null | head -1)
    case "${v:-}" in ''|0|*[!0-9]*) v="" ;; esac
    [ -n "$v" ] && { echo "$v"; return 0; }
  fi
  # c) 登记表兜底（utils/synth/blocks.tsv：$12 = cells；只认最后一条数字）
  v=$(awk -F'\t' -v t="$top" '!/^#/ && $2==t { c=$12; gsub(/[^0-9]/,"",c); if (c!="") x=c+0 } END{print x+0}' \
        utils/synth/blocks.tsv 2>/dev/null)
  [ "${v:-0}" -gt 0 ] 2>/dev/null && { echo "$v"; return 0; }
  return 0
}
cores_for_cells(){ # <cells> -> 核数
  local c=$1
  if   [ "$c" -le 20000 ];  then echo 2
  elif [ "$c" -le 100000 ]; then echo 4
  else echo 8; fi
}
apply_scale_cores(){ # <top> [bshort]：按规模设 N/DC_MC（AUTO_CORES=0 时不动）
  [ "${AUTO_CORES:-1}" = 1 ] || return 0
  local top=$1 bs=${2:-} cells n
  cells=$(cells_estimate "$top" "$bs")
  case "${cells:-}" in ''|*[!0-9]*) cells="" ;; esac
  if [ -z "$cells" ]; then
    log "scale: $top cells=unknown ⇒ keep N=$N DC_MC=$DC_MC（可用 DC_CELLS_HINT=<n> 指定）"
    return 0
  fi
  n=$(cores_for_cells "$cells")
  N=$n; DC_MC=$n; export DC_MC; mem_for_cores "$n"
  printf '%s\t%s\t%s\t%s\t%s\n' "$top" "$cells" "$n" "$MEM" "$(date -Iseconds)" >> "$OUT/scale.tsv" 2>/dev/null
  log "scale: $top cells=$cells ⇒ N=$N DC_MC=$DC_MC MEM=$MEM"
  return 0
}
# P3：非法组合显式告警（DC Expert 的 compile 不吃多核）
if [ "${EFFORT}" = "fast" ] && [ "${DC_MC:-0}" != "0" ]; then
  log "WARN: EFFORT=fast 走 compile（DC Expert）⇒ 多核 DC_MC=${DC_MC} 不生效（仅 compile_ultra 支持 -max_cores）"
fi
DC_JOB_REGISTRY=${DC_JOB_REGISTRY:-logs/synth/dc_jobs.tsv}
# 分块阶段模式：link = 只 elaborate+link+check/area（分钟级，回答「该块能否独立链接」）；
# compile = 继续综合出网表。默认 compile 保持旧行为。
BLK_MODE=${BLK_MODE:-compile}
WD_COMPILE="top_compile${RUN_TAG:+_${RUN_TAG}}"
WD_HIER="top_hier${RUN_TAG:+_${RUN_TAG}}"
# 远端文件表按 RUN_TAG 分名：并发/多视图（flop vs blackbox）作业共享 src/ 时，
# 单一 src/filelist.f 会被后提交的作业覆盖，先提交的作业若还没读表就会用错视图。
REMOTE_FL="filelist${RUN_TAG:+_${RUN_TAG}}.f"
# VIEW/SRAM_VIEW 的默认与校验在文件头参数解析段（VIEW=1 生成声明前移视图，诊断用；
# 真 RTL 应已合法，见 utils/rtl_fwdref_scan.py）。SRAM 视图（I-71）：
#   blackbox = 每个阵列整体黑盒（logs/synth/sram_blackbox/*.sv）；
#   flop     = rtl/mem 的阵列 wrapper 展开 + openpif_sram_model 黑盒桩。
SRAM_BBX_DIR=logs/synth/sram_blackbox
# 产物目录归一（utils/paths.sh: qy_path）：裸名 ⇒ $ROOT/temp/dc/<name>；仓内既有顶层目录
# 按仓相对路径；绝对路径必须落在仓内，否则 exit 2。mkdir 只接收归一后的路径。
_raw_out=$OUT
OUT=$(qy_path "$OUT" "logs/synth/run-$TS") || { echo "[dc_synth] --out 非法（见上）：$_raw_out" >&2; exit 2; }
log "out: $OUT"
# 多 Vt 默认按阶段（2026-11-30 DCRepair 实测结论）：
#   - `--stage blocks|hier`：默认 `DC_USE_VT=1`（X-05，块级多 Vt 正常，csr 块两版均 valid/rc=0）；
#   - `--stage compile|incr`（顶层）：默认 `DC_USE_VT=0`。原因：三库配方让 DC 在
#     `Implementation Selection` 后产生 75,608 条 OPT-1233，触发 `0x823b3dd→0x81dbb60`
#     链式属性查询空指针（`Fatal: Internal system error`；pristine+站点 license 同样崩 ⇒
#     与 offline 二进制无关）。显式传 `DC_USE_VT=1` 仍可覆盖（自行承担崩溃风险）。
if [ -z "${DC_USE_VT:-}" ]; then
case "$STAGE" in
    compile|incr|link) DC_USE_VT=0 ;;
    *)            DC_USE_VT=1 ;;
  esac
fi
export DC_USE_VT
log "multi-Vt: DC_USE_VT=$DC_USE_VT (stage=$STAGE)"
# 发布目录：per-run（stage-RUN_TAG-AGENT_TAG-ts），**累积**（不 --delete），并更新 <base>.latest 软链。
# @spec-why 旧默认是共享的 logs/synth/<stage> 且发布用 `rsync --delete`：任何一次带 --out 的运行
#   都会把别人已发布的产物按「只留本次文件」修剪掉（synth_flow 传 --out 时必然命中）。
LATEST_BASE=logs/synth/${STAGE}${RUN_TAG:+-${RUN_TAG}}
LATEST=${LATEST:-${LATEST_BASE}-${AGENT_TAG}-${TS}}
mkdir -p "$OUT" "$LATEST"
# 规模自适应核数（2026-12-07）：顶层/分层按上一轮同 top 的 cells 选；blocks 在每块提交前单独选
# 规模自适应核数（2026-12-07）：只对 compile|incr|hier 生效；blocks 在每块提交前单独选。
# link 是分钟级单线程 elaborate/link，按 2~8 核 + 48 GB 申请会让 LSF 按 rusage[mem] 排长队，
# 且白占 DC_SLOTS 槽位（F20）。
case "$STAGE" in
  compile|incr|incr_ddc|hier|all) apply_scale_cores "$TOP" ;;
  link) [ "$AUTO_CORES" = 1 ] && { N=1; DC_MC=0; export DC_MC; MEM=$MEM_BASE; } ;;
esac

# ---- 文件清单：显式包序 + SRAM 视图（blackbox=逐阵列黑盒 | flop=rtl/mem wrapper）----
# 文件表唯一来源：utils/synth/gen_filelist.py（default --sram-view flop，保留 wrapper 壳层）。
# 快照默认写到本次运行目录（不再刷新入库路径 synth/<top>/filelist/*.f）；
# 需要更新仓库快照时显式 DC_SNAPSHOT=1（发布/登记时），避免每次 DC 都把 main 工作树弄脏。
SNAPSHOT="$OUT/filelist.snapshot.f"
_fl_excl=()
[ -n "$GEN_EXCLUDE" ] && _fl_excl+=(--exclude-dir "$GEN_EXCLUDE")
[ -n "$GEN_EXCLUDE_FILES" ] && _fl_excl+=(--exclude-file "$GEN_EXCLUDE_FILES")
[ -n "$GEN_EXTRA_FILES" ] && _fl_excl+=(--extra-file "$GEN_EXTRA_FILES")
python3 utils/synth/gen_filelist.py --top "$TOP" --sram-view "$SRAM_VIEW" \
    "${_fl_excl[@]}" --out "$OUT/filelist.f" --snapshot "$SNAPSHOT" || { log "gen_filelist failed"; exit 3; }
[ -n "$GEN_EXCLUDE" ] && log "filelist excluded rtl dirs: $GEN_EXCLUDE"
[ -n "$GEN_EXCLUDE_FILES" ] && log "filelist excluded files: $GEN_EXCLUDE_FILES"
if [ "${DC_SNAPSHOT:-0}" = 1 ]; then
  mkdir -p "synth/$TOP/filelist"; cp "$SNAPSHOT" "synth/$TOP/filelist/$TOP.f"
  log "repo snapshot updated: synth/$TOP/filelist/$TOP.f (DC_SNAPSHOT=1)"
fi
log "sram view: $SRAM_VIEW ($(awk '!/^#/ && (/sram_blackbox\// || /rtl\/mem\/openpif_sram_/){n++} END{print n+0}' "$OUT/filelist.f") array entries)"
if [ "$VIEW" = 1 ]; then
  python3 utils/synth/dc_view.py --root . --out "$OUT/view" --filelist "$OUT/filelist.f" || {
    log "dc_view failed"; exit 3; }
  log "view generated: $OUT/view (manifest.json)"
fi
# sha 覆盖最终（可能被 dc_view 改写过路径的）文件表
sha256sum "$OUT/filelist.f" | awk '{print $1}' > "$OUT/filelist.sha256"

# ---- P0 证据完整性：本次构建的「树指纹 + 文件表指纹」（自证来源，2026-12-02）--------
# @spec-why 共享 DC_RROOT 时 `rsync rtl/` 会覆盖在飞作业的源码（I-257 复发，BpuTrain s7 实测网表
#   命中新寄存器=0、数等于别人的基线）。任何块级数必须能回答「编的是哪棵树」，故这里在**提交时**
#   算一次 rtl 指纹与文件表 sha，并 bake 进 dc.tcl（DC 会在 run.log 打印 PROVENANCE 行）。
RTL_FP=$(bash utils/rtl_fingerprint.sh 2>/dev/null | head -1 || true)
[ -n "${RTL_FP:-}" ] || RTL_FP=unknown
FILELIST_SHA=$(awk '{print $1}' "$OUT/filelist.sha256" 2>/dev/null || echo unknown)
# publish_qor 的 python 从环境读这些值（qor 与 run.log 用同一来源）
# 生效的 IO 边界值（生成期烘焙用同一份）：显式 0 保留（reg2reg-only 口径），未设置取 0.02。
IN_DELAY=${IN_DELAY:-0.02}
OUT_DELAY=${OUT_DELAY:-0.02}
export RTL_FP FILELIST_SHA AGENT_TAG EFFORT PERIOD SYN_DEFINES DC_MC UNC_NS UNC_HOLD_NS T0
export SRAM_VIEW IN_DELAY OUT_DELAY IO_MIN DC_AREA_OPT AREA_OPT
export DC_RROOT_EXPORT="$RABS" DC_HOST_EFFECTIVE="$HOST"
export DC_EXTRA_OPTS
# 约束轨道自证：early 脚本自行 exit ⇒ user.sdc/内联边界报告不会被 source（F5）。
[ -n "$EARLY_TCL" ] && export EARLY_TCL_EFFECTIVE="$EARLY_TCL"
# P1：用户 SDC（可选）。sha 与路径一并记录，供 dc_qor.json.provenance 自证。
SDC_SHA=""
if [ -n "${SDC_FILE:-}" ]; then
  [ -f "$SDC_FILE" ] || { log "SDC_FILE not found: $SDC_FILE"; exit 3; }
  SDC_SHA=$(sha256sum "$SDC_FILE" | awk '{print $1}')
  export SDC_FILE_EFFECTIVE="$SDC_FILE" SDC_SHA
  log "SDC: $SDC_FILE sha=${SDC_SHA:0:16}"
fi
# @spec-why 脚本在 driver 运行期被就地改写会产出"撕裂读"的数字（已发生两次：line 8xx 语法错 /
#   publish 不生成）。这里记录**提交时**的本脚本 sha；publish 时若已变化 ⇒ provenance 标
#   script_changed=true 且 valid=false，避免拿自证齐全的 provenance 去信一个半写脚本产出的数。
SELF_SHA=$(sha256sum "$0" 2>/dev/null | awk '{print $1}' || echo unknown)
export SELF_SHA SELF_PATH="$0"
log "provenance: rtl_fp=$RTL_FP filelist_sha=${FILELIST_SHA:0:16} rroot=$RABS agent=$AGENT_TAG effort=$EFFORT dc_mc=${DC_MC:-0}"

# @spec-why 共享盘 /home（9.5T 池）会被别人吃满 ⇒ DC 仍能跑完但
#   `report/qor.rpt` 写不出来（CMD-015），产物无 qor 却 rc=0 ⇒ 静默"假 FAIL"（I-395 实测：
#   R5 与 lsu 两笔按此作废）。提交前预检可用空间，不足直接 abort 并给明确原因。
DC_MIN_FREE_MB=${DC_MIN_FREE_MB:-2000}
# 预检对象 = 实际写入的根（$RABS 的挂载），不是 $HOME —— 2026-11-28：/home 满盘时
# DC_RROOT 指到 ${EDA_WORKROOT} 仍可跑，旧检查会误拦。
FREE_PATH=$(dirname "$RABS")
# 首次跑新 DC_RROOT 时目标目录尚不存在 ⇒ 先建（失败再回溯到最近存在祖先）再 df，
# 否则 df 返回空 ⇒ 落到下面 WARN 分支静默放行（守卫在最常见路径上失效）。
FREE_MB=$(ssh "$HOST" "p='$FREE_PATH'; mkdir -p \"\$p\" 2>/dev/null; while [ ! -d \"\$p\" ] && [ \"\$p\" != / ]; do p=\$(dirname \"\$p\"); done; df -m \"\$p\" 2>/dev/null | awk 'NR==2{print \$4}'" 2>/dev/null || true)
case "$FREE_MB" in ''|*[!0-9]*)
  log "WARN cannot read free space of $FREE_PATH on $HOST (got '$FREE_MB'); continuing"
  ;;
*)
  log "remote free: ${FREE_MB} MB at $FREE_PATH (min ${DC_MIN_FREE_MB})"
  if [ "$FREE_MB" -lt "$DC_MIN_FREE_MB" ]; then
    log "ABORT: 远端写入根($FREE_PATH)只剩 ${FREE_MB} MB (< ${DC_MIN_FREE_MB} MB)。DC 会跑完但写不出 report/qor.rpt"
    log "       （表现为 CMD-015 could not open output redirect file，产物无 qor、rc 仍为 0）。"
    log "       先释放空间（删本账号 ~/Thead/openpif/vcs 下 >2 天的旧编译目录最快），或 DC_MIN_FREE_MB=0 强制继续。"
    exit 4
  fi
  ;;
esac

# ---- 远端同步 ---------------------------------------------------------------
log "sync -> $HOST:$RABS"
ssh "$HOST" "mkdir -p $RABS/src/rtl $RABS/src/utils/synth $RABS/run" >/dev/null 2>&1 || { log "ssh $HOST failed"; exit 3; }
rsync -a --delete --exclude 'temp/' rtl/ "$HOST:$RABS/src/rtl/" >/dev/null || { log "rsync rtl failed"; exit 3; }
rsync -a utils/synth/ "$HOST:$RABS/src/utils/synth/" >/dev/null || { log "rsync utils/synth failed"; exit 3; }
# @spec-why 文件表 rsync 必须检查返回码：失败（最现实的是写入端 ENOSPC，而本脚本自己记载
#   远端节点 的 /home 池曾 100% 满）时远端会**沿用上一轮同名文件表**，DC 编出的是「另一个设计」，
#   而 PROVENANCE 里烘的是本地 sha ⇒ 日志与真实输入互相矛盾却不报错，publish 仍判 valid。
rsync -a "$OUT/filelist.f" "$HOST:$RABS/src/$REMOTE_FL" >/dev/null \
  || { log "rsync filelist failed（远端会沿用上一轮 $REMOTE_FL，拒绝继续）"; exit 3; }
# 库清单单一来源 synth/<top>/lib_list.tcl 必须同步到远端，否则 tcl 里那条 source 分支是死代码
# （恒走 env DC_DB 回退），多 Vt/宏库在 lib_list.tcl 里追加后 DC 侧不生效。
if [ -f "synth/$TOP/lib_list.tcl" ]; then
  ssh "$HOST" "mkdir -p $RABS/src/synth/$TOP" >/dev/null 2>&1 || { log "ssh mkdir synth/$TOP failed"; exit 3; }
  rsync -a "synth/$TOP/lib_list.tcl" "$HOST:$RABS/src/synth/$TOP/lib_list.tcl" >/dev/null \
    || { log "rsync synth/$TOP/lib_list.tcl failed"; exit 3; }
fi
# SRAM 黑盒视图（I-71）：文件表里的相对路径是 logs/synth/sram_blackbox/<mod>.sv，
# DC 端以 ../../src/<path> 解析 ⇒ 必须落在远端 src/logs/synth/sram_blackbox/。
if [ "$SRAM_VIEW" = "blackbox" ]; then
  ssh "$HOST" "mkdir -p $RABS/src/$SRAM_BBX_DIR" >/dev/null 2>&1
  rsync -a --delete "$SRAM_BBX_DIR/" "$HOST:$RABS/src/$SRAM_BBX_DIR/" >/dev/null \
    || { log "rsync sram_blackbox failed"; exit 3; }
fi
if [ -d "$OUT/view" ]; then
  rsync -a --delete "$OUT/view/" "$HOST:$RABS/src/view/" >/dev/null || { log "rsync view failed"; exit 3; }
fi
rsync -a utils/paths.sh "$HOST:$RABS/src/" >/dev/null; ssh "$HOST" "mkdir -p $RABS/src/designs/sdc" >/dev/null 2>&1; rsync -a designs/sdc/ "$HOST:$RABS/src/designs/sdc/" >/dev/null || { log "rsync designs/sdc failed"; exit 3; }
# 额外源（wrapper）：文件表里的相对路径按 ../../src/<path> 解析 ⇒ 逐个同步到同路径。
if [ -n "$GEN_EXTRA_FILES" ]; then
  IFS=',' read -ra _xf <<< "$GEN_EXTRA_FILES"
  for _f in "${_xf[@]}"; do
    _f=${_f#./}; _f=$(printf '%s' "$_f" | tr -d ' ')
    [ -n "$_f" ] || continue
    [ -f "$_f" ] || { log "GEN_EXTRA_FILES missing: $_f"; exit 3; }
    _fd=$(dirname "$_f")
    ssh "$HOST" "mkdir -p $RABS/src/$_fd" >/dev/null 2>&1
    rsync -a "$_f" "$HOST:$RABS/src/$_fd/" >/dev/null || { log "rsync extra $_f failed"; exit 3; }
  done
fi

# ---- dc.tcl 生成 ------------------------------------------------------------
gen_tcl(){ # wd top mode filelist(remote name)
  local wd=$1 top=$2 mode=$3 fl=$4
  # P2：家族清单（utils/synth/families/<top>.txt，行格式 "<name>\t<regex>"）烘成 tcl 列表
  local famf="$ROOT/utils/synth/families/$top.txt" fam_tcl="" n_ pat_
  # 本轮该 wd 实际喂给 DC 的文件表（块级是去重后的子集 $OUT/<wd>/filelist.f；顶层是全表）。
  # PROVENANCE 里烘的必须是**这个**文件表的 sha，否则 run.log 与真实输入互相矛盾（F1）。
  local _flf="$OUT/$wd/filelist.f" _flsha="unknown"
  [ -f "$_flf" ] || _flf="$OUT/filelist.f"
  [ -f "$_flf" ] && _flsha=$(sha256sum "$_flf" | awk '{print $1}')
  if [ -f "$famf" ]; then
    while read -r n_ pat_; do
      case "$n_" in ''|'#'*) continue ;; esac
      [ -n "${pat_:-}" ] && fam_tcl="$fam_tcl {$n_ $pat_}"
    done < "$famf"
  fi
  FAM_TCL="[list$fam_tcl]"
  mkdir -p "$OUT/$wd/report" "$OUT/$wd/netlist"
  # 边界值在此处由 bash 求值并替换占位符（生成期烘焙；后面所有 <<EOF 都已完成替换前写入，
  # 故用"先写临时文件再替换"的方式，避免依赖 heredoc 内的 tcl 运行时 env）。
  cat > "$OUT/$wd/dc.tcl" <<EOF
# backend=$DC_BACKEND；DC_LICENSE=${DC_LICENSE:-<unset>}（launcher 用它覆盖 SNPSLMD_LICENSE_FILE）
# 依据 tool notes (not published) §2/§3：离线只够本体，-gate_clock/-retime/-scan/-max_cores/
# report_power/-incremental 需要站点 FlexLM；缺 license 时它们会 SEC-12 并落未映射网表（area 0）。
# 多核（2026-12-01 实测）：默认沿用 -n 值；DC_MC>0 时先关资源检查再请求核数
# （真拿到 2.78/6.36 核且 QoR 与 1 核逐位相同，但高 load 节点上墙钟变慢 ⇒ 仅在空闲节点开）
if {[info exists env(DC_MC)] && \$env(DC_MC) ne "" && \$env(DC_MC) ne "0"} {
  set_app_var disable_multicore_resource_checks true
  set_host_options -max_cores \$env(DC_MC)
  puts "INFO-MC: resource-checks off, max_cores=\$env(DC_MC)"
} else {
  set_host_options -max_cores $N
}
# 跳过 Implementation Selection（实测 1.34x；代价 WNS −0.08 ns / TNS ×1.53 ⇒ 仅预检用）
if {[info exists env(DC_SKIP_IMPLSEL)] && \$env(DC_SKIP_IMPLSEL) eq "1"} {
  set_app_var compile_implementation_selection false
  puts "INFO-MC: compile_implementation_selection=false"
}
set_app_var sh_enable_page_mode false
# 报告精度：默认 2 位会把小负 slack 打成 "0.00"（如 -4.4 ps ⇒ 0.00），
# 导致「0.00 是真 0 还是微负」无法判定（2026-12-07 实测）。
set_app_var report_default_significant_digits 4
set_app_var hdlin_enable_hier_map true
# P0 证据：本次构建的树指纹/文件表/根/后端（run.log 可见，供任何块级数自证来源）
puts "PROVENANCE: rtl_fp=$RTL_FP filelist_sha=$_flsha dc_rroot=$RABS host=$HOST agent=$AGENT_TAG effort=$EFFORT area_opt=$AREA_OPT dc_mc=${DC_MC:-0} period_ns=$PERIOD unc_ns=$UNC_NS/$UNC_HOLD_NS io_ns=${IN_DELAY:-0.02}/${OUT_DELAY:-0.02}/$IO_MIN sram_view=$SRAM_VIEW defines=[list $SYN_DEFINES_TCLLIST] extra_opts=[list $DC_EXTRA_OPTS] top=$top stage=$STAGE"
set_app_var timing_enable_multiple_clocks_per_reg true
# I-71: SRAM 阵列以 (* blackbox *) 空体模块给出（logs/synth/sram_blackbox/*.sv）。
# 实测 V-2023.12：定义存在且体为空的模块会被 link 直接绑定为空设计（check_design
# 报 LINT-55 "does not contain any cells or nets"），无需额外开关——本站没有
# link_create_black_boxes 这个 app var（设它会报 CMD-104 "not an application
# variable"），所以这里不设；阵列实例数用下面的 ref_name 过滤统计。

set search_path [list . ../../src ../../src/rtl ../../src/utils/synth ../../src/view/rtl]
# 库清单单一来源：synth/<top>/lib_list.tcl（与 FM/PT 共用）；缺文件时回退环境变量。
if {[file exists ../../src/synth/$top/lib_list.tcl]} {
  source ../../src/synth/$top/lib_list.tcl
  set target_library \$DC_TARGET_LIBS
} else {
  set target_library [list \$env(DC_DB)]
}
# 多 Vt（SVT+LVT+ULVT + dont_use 最慢的 SVT D1）是 test920 把整核推到 2.5 GHz 的关键配方
# （test920/synth/dc_common.tcl:25-52 + run_synth.sh 的 P-vt 变体：SVT+LVT+ULVT、unc 0.10、no retime）。
# 我们此前只用 SVT ⇒ 块级数系统性偏悲观。**2026-11-30 X-05：全局默认开（DC_USE_VT=1）**；
# 代价：面积 +11.8%、leakage ≈×8 ⇒ SC-1-13（TDP ≤5 W）需重算。A/B 时用 DC_USE_VT=0 取 SVT 口径。
# 注意：本段位于**未加引号 heredoc** 内 ⇒ 所有 tcl 变量必须写成 \$...，注释里不得出现未转义反引号。
if {[info exists env(DC_USE_VT)] && \$env(DC_USE_VT) eq "1"} {
  foreach l [list \$env(DC_LVT) \$env(DC_ULVT)] {
    if {[file exists \$l]} { lappend target_library \$l } else { puts "WARNING: multi-Vt lib missing: \$l" }
  }
  set link_library [concat "*" \$target_library]
  set _nsvt 0
  # 语义（V-2023.12 man cat2/set_dont_use.2:34-35）：不带 -power 的 set_dont_use 只把这些 cell
  # 排除出 target library，"are still available for clock-gate mapping" ⇒ 不会静默关掉 ICG。
  # 本段只排 SVT-D1（慢速组合单元），不碰 */CLK*；若将来要限制可用 ICG，必须用 -power
  # （pwr_cg_dont_use），否则 set_clock_gating_style + compile_ultra -gate_clock 仍会用它们。
  foreach_in_collection _lb [get_libs *] {
    set _ln [get_object_name \$_lb]
    if {![regexp {svt} \$_ln]} { continue }
    set _c [get_lib_cells -quiet "\$_ln/*D1BWP240H8P57CPDSVT"]
    if {[sizeof_collection \$_c] > 0} { incr _nsvt [sizeof_collection \$_c]; set_dont_use \$_c }
  }
  puts "INFO: multi-Vt mapping enabled, dont_use SVT-D1 cells=\$_nsvt"
}
set link_library    [concat "*" \$target_library]
# min 库（hold）：target_library = **慢角（max/setup）**，set_min_library -min_version = **快角（min/hold）**，
# 方向不能反，且 min 库**不得**进 link_library/target_library（V-2023.12 man
# cat2/set_min_library.2:13-32、cat2/set_operating_conditions.2:55-57；DCUG p.11-18）。
# 未声明 min 时 hold 的 min 延迟取自 max（慢）库 ⇒ data path min 被高估 ⇒ hold 偏乐观，
# 该结论**不可当签核值**（DC 侧 hold 只认 PT + ff 角）。这里显式化：给了 DC_MIN_DB 才配，
# 并在 dc_qor.provenance.min_lib 记录实际使用值（null = 未配，hold 不可签核）。
if {[info exists env(DC_MIN_DB)] && \$env(DC_MIN_DB) ne ""} {
  if {[file exists \$env(DC_MIN_DB)]} {
    set_min_library [lindex \$target_library 0] -min_version \$env(DC_MIN_DB)
    puts "INFO-MINLIB: max=[lindex \$target_library 0] min=\$env(DC_MIN_DB)（min 不进 link/target）"
  } else {
    puts "WARNING-MINLIB: DC_MIN_DB 不存在: \$env(DC_MIN_DB)（hold 退回 max 库，不可签核）"
  }
} else {
  puts "WARNING-MINLIB: 未设 DC_MIN_DB ⇒ min/hold 分析与 setup 同库（不可签核级 hold）"
}
# WORK 设计库按 SRAM 视图分目录：同一 run/<wd> 先后跑 flop/blackbox 时，analyze 缓存按库内
# 时间戳工作，共用 WORK 会留下上一视图的 design unit（网表里出现"不该有的层次"）。
define_design_lib WORK -path ./WORK_$SRAM_VIEW
# ---- early.tcl（bottom-up 顶层）：库已设好、文件表还没 analyze ⇒ 脚本自己做
# read_ddc(块) → analyze(glue) → elaborate → link → freeze → compile → write → exit。
# 放在这里而不是 extra.tcl（extra 在 elaborate/link 之后）是为了不让块 RTL 先建出
# GTECH 设计把 read 进来的 ddc 版遮住（UIO-92）。
# 注意：early 脚本按约定自行 exit ⇒ 其后的 user.sdc / 内联 BF 报告 / extra.tcl 全部不执行
# （dc_synth 的参数层已拒绝 --early-tcl 与 --sdc 同给；dc_qor.provenance.constraint_track=early）。
if {[file exists ./early.tcl]} {
  puts "INFO-EARLY: sourcing ./early.tcl (bottom-up top flow; dc.tcl 后续约束段在其 exit 后不再执行)"
  source ./early.tcl
}

if {"$mode" eq "incr_ddc"} {
  # 增量：直接读上次的已映射 ddc，跳过 analyze/elaborate/link（首轮 wall 的大头之一）。
  puts "INFO-INCR: read_ddc netlist/${top}.ddc (skip analyze/elaborate)"
  read_ddc netlist/${top}.ddc
  current_design $top
  set_verification_top
  check_design > report/check_design.rpt
} else {
set files [list]
set SYN_DEFINES_LIST [list $SYN_DEFINES_TCLLIST]
set fh [open "../../src/$fl" r]
while {[gets \$fh line] >= 0} {
  set line [string trim \$line]
  if {\$line ne "" && [string index \$line 0] ne "#"} { lappend files \$line }
}
close \$fh
foreach f \$files {
  if {[llength \$SYN_DEFINES_LIST] > 0} {
    analyze -format sverilog -define \$SYN_DEFINES_LIST "../../src/\$f"
  } else {
    analyze -format sverilog "../../src/\$f"
  }
}
elaborate $top
link
current_design $top
# 约束解释阶段不改 set_units（会把 0.400 ns 的 period 当 0.400 ps）。单位恒 ns；
# report/units.rpt 由下方（所有 mode 都会走到）的权威块统一写一次。
if {[catch {file mkdir report} _uerr]} {
  puts "WARN: report dir create failed: \$_uerr"
}
set_verification_top
check_design > report/check_design.rpt
}

set clk_port ""
foreach p {clk_i clk sys_clk_i} {
  if {[llength [get_ports -quiet \$p]] > 0} { set clk_port \$p; break }
}
if {\$clk_port eq ""} {
  puts "WARNING: no clock port (clk_i/clk/sys_clk_i) found; timing report will be empty"
} else {
  create_clock -name clk -period $PERIOD [get_ports \$clk_port]
  # setup/hold 分开设（一刀切 = hold 也被 50 ps 约束，系统性多插 hold buffer；签核 A 的 tt 是 0.050/0.030）
  set_clock_uncertainty -setup $UNC_NS      [all_clocks]
  set_clock_uncertainty -hold  $UNC_HOLD_NS [all_clocks]
}
foreach p {clk sys_clk_i} {
  if {\$p ne \$clk_port && [llength [get_ports -quiet \$p]] > 0} {
    create_clock -name clk_\$p -period $PERIOD [get_ports \$p]
    set_clock_uncertainty -setup $UNC_NS      [get_clocks clk_\$p]
    set_clock_uncertainty -hold  $UNC_HOLD_NS [get_clocks clk_\$p]
  }
}
# 复位端口名随块而变（core_top: rst_n；l2 等块: rst_n_i）⇒ 逐个试，别只认一个名字。
foreach _rp {rst_n rst_n_i rst_ni rst_n_in reset_n reset_n_i reset_ni} {
  if {[llength [get_ports -quiet \$_rp]] > 0} { set_false_path -from [get_ports \$_rp] }
}
# ---- I/O 边界延迟：IN_DELAY / OUT_DELAY（max）+ IO_MIN（min）（ns，环境变量）----
# 必须在 compile 之前设，否则 report_qor 时 current_design 状态已变、结果不可信
# （2026-11-26 实测：在 dc.tcl 末尾追加 set_input_delay 会得到 levels 7 / area 0 的假报告）。
# 口径：reg2reg = PERIOD − uncertainty − IN_DELAY − OUT_DELAY，与 timing_playbook 一致。
# min 侧必须单独给：只下 max 时 DC 把同一个值当 min 用 ⇒ IO hold 被凭空收紧（A 的 min=5 ps）。
# 注意：本 heredoc 未加引号 ⇒ tcl 变量必须写成 \$（只有 $PERIOD/$IO_MIN 由 bash 展开）。
# 边界值在**生成时由 bash 烘焙**（不依赖运行时 env：site launcher 会清环境，
# \`$::env(IN_DELAY)\` 在 dc_shell 里取不到；2026-11-26 RnDepth 实测 required 仍 0.43）。
set in_delay  @IN_DELAY@
set out_delay @OUT_DELAY@
set io_min    $IO_MIN
if {![string is double -strict \$in_delay]}  { puts "ERROR: IN_DELAY not a number";  exit 2 }
if {![string is double -strict \$out_delay]} { puts "ERROR: OUT_DELAY not a number"; exit 2 }
set has_boundary 0
if {\$clk_port ne "" && (\$in_delay > 0.0 || \$out_delay > 0.0)} {
  set has_boundary 1
  set non_clk_in [remove_from_collection [all_inputs] [get_ports \$clk_port]]
  if {\$in_delay > 0.0}  {
    set_input_delay  -clock clk -max \$in_delay  \$non_clk_in
    set_input_delay  -clock clk -min \$io_min    \$non_clk_in
  }
  if {\$out_delay > 0.0} {
    set_output_delay -clock clk -max \$out_delay [all_outputs]
    set_output_delay -clock clk -min \$io_min    [all_outputs]
  }
  puts "BOUNDARY: in_max=\$in_delay ns out_max=\$out_delay ns io_min=\$io_min ns (period $PERIOD ns)"
}
# ---- 实验注入点：--extra-tcl 的 tcl 在编译前 source（默认无该文件 ⇒ 行为不变）----
# 用途：set_path_group / set_max_fanout / set_dont_touch / set_optimize_registers 等
# 必须在 compile 之前生效的约束与属性；tcl 内可自行 compile/report 后 exit 接管全流程。
# P1：用户 SDC（--sdc）。compile 之前 source；与 extra.tcl 同一注入点、但先于它。
# 只在文件非空时 source（未给 --sdc 时 run_job 会把旧 user.sdc 截成 0 字节，避免吃到上一轮约束）。
if {[file exists ./user.sdc] && [file size ./user.sdc] > 0} {
  puts "SDC: sourcing ./user.sdc (sha=$SDC_SHA)"
  source ./user.sdc
}
if {[file exists ./extra.tcl]} {
  puts "INFO-EXTRA: sourcing ./extra.tcl before compile"
  source ./extra.tcl
}
if {"$mode" eq "link"} {
  # I-71 证据：统计 SRAM 阵列宏实例（ref_name 过滤；黑盒模块在 check_design 里
  # 报 LINT-55，38 个 design）。
  if {![catch {set arr [get_cells -hierarchical -quiet -filter "ref_name =~ openpif_sram_*"]} e]} {
    puts "INFO-BBX: SRAM array macro instances = [sizeof_collection \$arr]"
  } else {
    puts "WARNING: array macro count query unsupported: \$e"
  }
  # 每条报告单独 catch：任一报告出错不能让 tcl 中断，否则会落到 compile_ultra
  # （V-2023.12 的 report_design -check 就是 unknown option '-check' CMD-010）。
  catch {report_timing -max_paths 5 > report/timing_precompile.rpt}
  catch {report_area > report/area_precompile.rpt}
  catch {report_area -hierarchy > report/area_hier_precompile.rpt}
  exit
}
# SVF：记录 ungroup / rename / retime / scan 等实现映射，供 Formality 做 LEC（签核链要求）。
# 没有 svf 时 -retime/-gate_clock/-scan 产出的网表无法与 RTL 做等价性检查。
# set_svf 是本体功能（不走 SITE-LIC）；catch 起来避免个别版本差异中断整轮。
catch {set_svf netlist/${top}.svf}
# ---- TS-18 分层综合：块级 ddc + 顶层 link + 顶层增量优化 --------------------
# 前提：各块已由 "--stage blocks --blocks <dir>:<top> ..." 出过 netlist/<top>.ddc。
# 这里把块 ddc 读回 WORK（同名设计取代 RTL 版本）、link、把块设计 set_dont_touch，
# 只优化顶层胶合与跨边界逻辑。块内时序由块级综合负责，边界时序需 SDC（TS-19）配合。
# ---- 报告单位：保持 ns，**不**切 ps（2026-12-11 实测 IFS-001）----
# @spec-why 'set_units -time ps' 在本流程里不可能生效：unit 在 link 绑定 ns 库时就已锁定，
#   之后（无论放在 create_clock 之前还是之后）DC 都只打印
#   'Error: Unit conflict found: Constraint time unit is ps; main library time unit is ns. (IFS-001)'
#   而 Time_unit 仍是 1.0e-09 ns（探针 p1/p2 的 units_*.rpt 逐字可见）。旧实现因此白留一条
#   'Error:'（被判据四元组 #1 计入 error_count / valid）和一行假的 "monitor table in ps"。
#   要真拿到 ps 只能在读库前设单位 ⇒ 0.400 会被当 0.400 ps，整条 ns 约束全错。故单位恒 ns，
#   监控侧按 report/units.rpt 的 Time_unit 自行折算（wait_jobs_watch 已实现 ns→ps ×1000）。
if {[catch {report_units > report/units.rpt} _uerr]} {
  puts "WARN: report_units failed: \$_uerr"
}
if {"$AREA_OPT" eq "1"} { set_max_area 0; puts "INFO-AREA: set_max_area 0 (area-min subject to timing)" }; if {"$mode" eq "hier"} {
  set HIER_BLOCKS [list $BLOCKS]
  set nread 0
  foreach spec \$HIER_BLOCKS {
    set b  [lindex [split \$spec :] 0]
    set bt [lindex [split \$spec :] 1]
    set f ../blk_\$b/netlist/\$bt.ddc
    if {[file exists \$f]} {
      read_ddc \$f
      incr nread
      puts "INFO-HIER: read block ddc \$f"
    } else {
      puts "WARNING: INFO-HIER: missing block ddc \$f (run '--stage blocks' first); \$bt stays RTL"
    }
  }
  # ---- D9 护栏（2026-12-01 FastSynth）：缺块不得静默退化成「全 RTL compile」----
  # 上面缺块只打 WARNING 就继续 ⇒ 接着对整核 RTL 跑 compile_ultra（20 h 量级）。
  # 2026-12-01 实测：别名漏建时 blocks_read=2/12 仍照跑 1700 s 才被人工发现。
  # 需灰度/逐块上线时显式 DC_HIER_ALLOW_PARTIAL=1（默认严格；不设即报错退出）。
  set _nreq [llength \$HIER_BLOCKS]
  if {\$nread < \$_nreq} {
    puts "ERROR-HIER: blocks_read=\$nread < requested=\$_nreq（缺块会退化成全 RTL compile）"
    if {![info exists env(DC_HIER_ALLOW_PARTIAL)] || \$env(DC_HIER_ALLOW_PARTIAL) ne "1"} { exit 9 }
    puts "WARNING-HIER: DC_HIER_ALLOW_PARTIAL=1 ⇒ 继续（该轮产物不得当网表）"
  }
  link
  current_design $top
  set_verification_top
  # ---- D10 护栏（2026-12-01 FastSynth）：读到 ≠ 绑上（参数化块）----
  # 参数化块（l2/issue）的 ddc 顶层名不带 param 后缀，而本设计的实例被 elaborate 成
  # openpif_l2_top_1_1_1_411242 / openpif_issue_top_1_1_1_1 ⇒ read_ddc 不替换实例；
  # 且下面的 set_dont_touch 用 \${bt}* 会连**在用**的 param 设计一起冻死（GTECH 进网表）。
  # 判据只看 design 列表（便宜，不枚举 cell）：存在 \`<top>_<N>_<N>…\`（≥2 个数字段）的 mangled
  # design ⇒ 没绑上。用「两个数字段」而不是「一个」是为了避开 \`openpif_lsu_nc_path_2\` 这类
  # 实例名后缀的误报（已用 fnmatch 对真实 design 名核过）；单参数模块会漏检（本仓 l2/issue 都是 4 参数）。
  set _unbound [list]
  foreach spec \$HIER_BLOCKS {
    set bt [lindex [split \$spec :] 1]
    if {[sizeof_collection [get_designs -quiet [format "%s_\[0-9\]*_\[0-9\]*" \$bt]]] > 0} {
      lappend _unbound \$bt
    }
  }
  if {[llength \$_unbound] > 0} {
    puts "ERROR-HIER: unbound block ddc（顶层实例未指向 read 的 ddc，参数化设计名不匹配）: \$_unbound"
    puts "ERROR-HIER: 修法：给该块加同参 wrapper（让 ddc 里出现 param 后缀名），或把它从 --blocks 去掉留在顶层"
    if {![info exists env(DC_HIER_ALLOW_PARTIAL)] || \$env(DC_HIER_ALLOW_PARTIAL) ne "1"} { exit 10 }
    puts "WARNING-HIER: DC_HIER_ALLOW_PARTIAL=1 ⇒ 继续（该块会停在 RTL/GTECH，网表不完整）"
  }
  set nhold 0
  foreach spec \$HIER_BLOCKS {
    set bt [lindex [split \$spec :] 1]
    foreach_in_collection d [get_designs -quiet \${bt}*] {
      set_dont_touch [get_object_name \$d] true
      incr nhold
    }
  }
  puts "INFO-HIER: blocks_read=\$nread dont_touch_designs=\$nhold effort=$EFFORT"
  if {"$EFFORT" eq "fast" || "$EFFORT" eq "medium"} {
    compile -incremental -map_effort medium -area_effort low
  } elseif {"$EFFORT" eq "low"} {
    # V-2023.12 的 -map_effort 只接受 medium|high（low 非法，会 CMD 报错）；low 档映射到 medium
    compile -incremental -map_effort medium -area_effort low
  } else {
    compile_ultra -incremental -no_autoungroup
  }
} elseif {"$mode" eq "incr"} {
  # --stage incr 只依赖上一轮残留的 netlist/<top>.ddc；缺了就**必须报错**，不能静默落到
  # 下面的全量 compile_ultra（20 h 级且没有 ALLOW_FULL_CORE 守卫）。
  if {![file exists netlist/${top}.ddc]} {
    puts "ERROR-INCR: netlist/${top}.ddc 不存在（--stage incr 需要上一轮同目录产物；或改用 --stage incr_ddc --seed-ddc <ddc>）"
    exit 11
  }
  read_ddc netlist/${top}.ddc
  compile_ultra -incremental -no_autoungroup
} elseif {"$mode" eq "incr_ddc"} {
  compile_ultra -incremental -no_autoungroup
} elseif {"$EFFORT" eq "fast" || "$EFFORT" eq "medium"} {
  # 可综合性优先 / classic compile：单次 compile、中等 mapping effort，不跑 compile_ultra 的数百相位。
  compile -map_effort medium -area_effort low
} elseif {"$EFFORT" eq "low"} {
  # baseline-fallback：最低 mapping effort，只求「0 error + 真映射网表」（cells/area 非 0），QoR 不作基线。
  # 同上：low 非法 ⇒ 用 medium
  compile -map_effort medium -area_effort low
} else {
  compile_ultra -no_autoungroup $DC_EXTRA_OPTS
}; if {"$AREA_OPT" eq "1"} { source ../../src/utils/synth/dc_area_safe.tcl; area_opt_safe ${top} }
# 单一单位口径：全流程恒 ns（见上 IFS-001 注记），因此 write_sdc / report_timing / report_qor
# 的数值与 qor 解析口径（ns）天然一致，不需要来回切 set_units。
write -format ddc -hierarchy -output netlist/${top}.ddc
write -format verilog -hierarchy -output netlist/${top}.syn.v
write_sdc netlist/${top}.sdc
catch {report_area -hierarchy > report/area_hier.rpt}
catch {report_area > report/area.rpt}
catch {report_timing -max_paths 20 -nworst 3 > report/timing.rpt}
# hold（min）侧必须单独取数：DC 块级报告此前只有 setup 段，"块级 hold"在台账里不存在。
# 映射后才有效（GTECH 阶段 is_mapped=0 ⇒ min 报告无意义；link 阶段在上面的 early exit 里已返回）。
catch {report_timing -delay_type min -max_paths 20 -nworst 3 > report/timing_min.rpt}
# 约束完整性（kb-synopsys Q5）：\`unconstrained_endpoints\` 只覆盖 max/setup，且被 false path
# 覆盖的端点**不计入** ⇒ 不能单独当门。这里显式 include 其余项并列成报告供判定；
# generic 检查在映射后才有意义（pre-map 必然非 0），所以不设硬门。
catch {check_timing -include {data_check_no_clock clock_no_period} > report/check_timing.rpt}
catch {report_qor > report/qor.rpt}
if {\$has_boundary} {
  # 边界报告的错误必须可见（catch 静默会让"空报告"看起来像"无违例"）
  if {[catch {report_qor > report/qor_boundary.rpt} msg]} { puts "BOUND-ERR qor: \$msg" }
  set r2r_from [all_registers -clock_pins]
  set r2r_to   [all_registers -data_pins]
  puts "BOUND-SETS from=[sizeof_collection \$r2r_from] to=[sizeof_collection \$r2r_to]"
  if {[catch {report_timing -max_paths 20 -nworst 3 -from \$r2r_from -to \$r2r_to \
      > report/timing_boundary.rpt} msg]} { puts "BOUND-ERR timing: \$msg" }
  puts "BOUNDARY-DONE has_boundary=1"
}
catch {report_constraint -all_violators > report/violators.rpt}
# P2：家族定向报告（非 worst 家族在 compile 中不会被优化，必须单独取数）
set fam_defs $FAM_TCL
foreach fd \$fam_defs {
  set fname [lindex \$fd 0]
  set fpat  [lindex \$fd 1]
  set fpins [get_pins -hier -quiet -filter "full_name =~ *\${fpat}*_reg*/D"]
  if {[sizeof_collection \$fpins] == 0} {
    set fpins [get_pins -hier -quiet -filter "full_name =~ *\${fpat}*"]
  }
  if {[sizeof_collection \$fpins] > 0} {
    catch {report_timing -max_paths 20 -nworst 3 -to \$fpins > report/family_\${fname}.rpt}
    puts "FAMILY: \$fname pins=[sizeof_collection \$fpins] report=report/family_\${fname}.rpt"
  } else {
    puts "FAMILY: \$fname pins=0 (skipped)"
  }
}
exit
EOF
  # EXTRA_TCL 的 tcl 由 run_job rsync 成远端 run/<wd>/extra.tcl，被上面的注入点 source。
  # （旧写法 `cat >> dc.tcl` 追加在 exit 之后，永远不会执行。）
  if [ -n "$EXTRA_TCL" ]; then
    [ -f "$EXTRA_TCL" ] || { log "EXTRA_TCL not found: $EXTRA_TCL"; return 3; }
    cp "$EXTRA_TCL" "$OUT/$wd/extra.tcl"
  fi
  # 生成期烘焙 IN_DELAY/OUT_DELAY/IO_MIN（site launcher 会清环境，tcl 内 $::env 不可靠）
  # 2026-12-08 修：默认必须与 run.sh 里写的一致（0.02）。此前这里是 0.0，而 run.sh 写 0.02
  # 且 tcl 侧是**生成期烘焙**（不读 env）⇒ 提交方不显式 export IN_DELAY 时 dc.tcl 实际是 0，
  # 端口起点路径不进 report_timing（I-BLOCK-RECIPE 的 io 盲区）。实测：l2 blocks run
  # run.log "single-clock ... IO data in=861" 且**没有** BOUNDARY 行，即 has_boundary=0。
  # 非数字（如 `0.02ns` / `20ps`）以前被**静默清零**——那正好等于关掉整个 IO 盲区修复，
  # 且 tcl 里的 `string is double` 断言永远不可达。现在直接拒绝提交。
  local _in="${IN_DELAY:-0.02}" _out="${OUT_DELAY:-0.02}" _imin="${IO_MIN:-0.0}"
  case "$_in"   in ''|*[!0-9.]*) log "REFUSE: IN_DELAY='$_in' 不是数字（ns，例 0.02）";  return 3 ;; esac
  case "$_out"  in ''|*[!0-9.]*) log "REFUSE: OUT_DELAY='$_out' 不是数字（ns，例 0.02）"; return 3 ;; esac
  case "$_imin" in ''|*[!0-9.]*) log "REFUSE: IO_MIN='$_imin' 不是数字（ns）";           return 3 ;; esac
  awk -v i="$_in" -v o="$_out" -v m="$_imin" \
      '{gsub(/@IN_DELAY@/, i); gsub(/@OUT_DELAY@/, o); gsub(/@IO_MIN@/, m); print}' \
      "$OUT/$wd/dc.tcl" > "$OUT/$wd/dc.tcl.tmp" && mv "$OUT/$wd/dc.tcl.tmp" "$OUT/$wd/dc.tcl"

  # @spec-why 断言（放在烘焙**之后**）：未加引号 heredoc 里一个未转义的 $ 会让 bash 在 set -u 下中途
  # abort，留下 0 字节 dc.tcl —— 远端 13 秒空跑 RC=0、无报告，极易被当成 real FAIL 或假绿
  # （2026-11-28 实测三次）。同类事故：flat_fdsu_dnt.tcl 漏带留下 @IN_DELAY@。
  _tclsz=$(wc -c < "$OUT/$wd/dc.tcl" 2>/dev/null || echo 0)
  if [ "${_tclsz:-0}" -lt 1000 ] || grep -qE '@IN_DELAY@|@OUT_DELAY@|@IO_MIN@' "$OUT/$wd/dc.tcl" 2>/dev/null; then
    echo "[dc_synth] FATAL: 生成物 $OUT/$wd/dc.tcl 无效（size=${_tclsz}B，或含未替换占位符）" >&2
    echo "  常见原因：未加引号 heredoc 里有未转义的 tcl 变量/反引号；或 --extra-tcl 缺失导致烘焙未跑。" >&2
    exit 12
  fi
  return 0
}

# ---- 提交/等待/回收 ----------------------------------------------------------
: > "$OUT/jobs.txt"
# 远端 run.sh 生成（独立成函数：DC_DRY 也要能产出 run.sh 供审阅/验收）。
# 许可/本体的关系（tool notes (not published) §2/§3）：site launcher 会把
# SNPSLMD_LICENSE_FILE 覆盖成 ${DC_LICENSE:-127.0.0.1 proxy}，所以站点 license 只能经
# DC_LICENSE 传；stock 后端走 module + 站点 FlexLM，**不要**再注入 DC_LICENSE。
gen_run_sh(){ # wd
  local wd=$1
  {
    echo '#!/bin/bash'
    # 存活标记（2026-12-07）：run.sh 运行期写 .alive（自身 PID）+ 每 30 s 刷新 .beat。
    # wait 侧在 LSF 记录查不到（查询抖动/记录被清）时靠它区分「真的结束」与「只是查不到」。
    # @spec-why 用心跳 mtime 而不只看 PID：作业跑在 exec host 上，登录节点 `kill -0 <pid>`
    #   拿不到别的机器的 PID（会误判"已死"）；.beat 走共享盘，跨主机可靠。
    echo 'echo $$ > '"$RABS/run/$wd/"'.alive'
    echo 'touch '"$RABS/run/$wd/"'.beat'
    echo '( while :; do touch '"$RABS/run/$wd/"'.beat 2>/dev/null; sleep 30; done ) &'
    echo '_beater=$!'
    echo "_cleanup(){ kill \$_beater 2>/dev/null; rm -f $RABS/run/$wd/.alive $RABS/run/$wd/.beat; }"
    echo 'trap _cleanup EXIT'
    echo "trap '_cleanup; exit 143' TERM INT"
    echo "export DC_DB=$DC_DB_REMOTE"
    # 多 Vt 库路径（与 DC_DB 同族：把 _svt_ 换成 _lvt_/_ulvt_，svttt→lvttt/ulvttt）
    # 字符串替换在 DC_DB_REMOTE 不含这些 token 时会退化成"同一个库"（多 Vt 静默失效，
    # 而 dont_use 统计仍会打印）⇒ 这里显式断言并告警。
    local _lvt _ulvt
    _lvt=$(printf '%s' "$DC_DB_REMOTE" | sed -e 's/_svt_/_lvt_/g' -e 's/svttt/lvttt/g')
    _ulvt=$(printf '%s' "$DC_DB_REMOTE" | sed -e 's/_svt_/_ulvt_/g' -e 's/svttt/ulvttt/g')
    [ "$_lvt" = "$DC_DB_REMOTE" ] && log "WARN: DC_LVT 与 DC_DB 相同（DC_DB_REMOTE 不含 _svt_/svttt）⇒ 多 Vt 退化为单库"
    [ "$_ulvt" = "$DC_DB_REMOTE" ] && log "WARN: DC_ULVT 与 DC_DB 相同（同上）⇒ 多 Vt 退化为单库"
    echo "export DC_LVT=$_lvt"
    echo "export DC_ULVT=$_ulvt"
    echo "export DC_USE_VT=${DC_USE_VT}"
    # min 库（hold 用的快角）：只有显式给 DC_MIN_DB 才导出；dc.tcl 里 set_min_library 取它，
    # 并在 dc_qor.provenance.min_lib 记录（空 = hold 用 max 库，不可签核）。
    echo "export DC_MIN_DB='${DC_MIN_DB:-}'"
    echo "export DC_MC=${DC_MC:-}"
    echo "export DC_SKIP_IMPLSEL=${DC_SKIP_IMPLSEL:-0}"
    # I/O 边界 env：必须在 dc_shell 之前，且**生成时取值**（双引号 => 提交端展开；
    # 单引号会把 ${X:-0.0} 原样写进 run.sh，而 LSF 不保证转发 env ⇒ 恒为 0）
    # 2026-12-08 I-BLOCK-RECIPE：默认 0 会让**输入端口路径不进 report_timing**
    # （实测 fpu 20 条路径里 input-port 起点 = 0），历史 fetch/bpu/fpu「MET」因此不可信。
    # 新默认 0.02 ns；仅作 reg2reg 口径时才显式 IN_DELAY=0 OUT_DELAY=0，并在报告标注。
    echo "export IN_DELAY=${IN_DELAY:-0.02}"
    echo "export OUT_DELAY=${OUT_DELAY:-0.02}"
    if [ "$DC_BACKEND" = "stock" ]; then
      echo '# stock backend: 站点 FlexLM（module load 后直接起 dc_shell，切勿覆盖 SNPSLMD_LICENSE_FILE）'
      echo 'source /eda_tools/bashrc_sample >/dev/null 2>&1'
      echo "module load $DC_MODULE >/dev/null 2>&1"
      echo "cd $RABS/run/$wd"
      echo "${DC_SHELL_BIN:-dc_shell} -f dc.tcl > run.log 2>&1"
    else
      echo '# offline backend: v2 ELF 离线满足条件 6 项高级特性（-gate_clock/-retime/-scan/-max_cores/report_power/-incremental）。'
      # @spec-why DC_LICENSE 只有**显式 opt-in** 时才写进 run.sh：作业由 bsub 起 ./run.sh，
      #   父进程环境不进作业；launcher 会覆盖外层 SNPSLMD_LICENSE_FILE，故非空值必须写进脚本。
      #   默认离线（不写）——v2 的判定补丁已不依赖 license；空串会落回 launcher 缺省 127.0.0.1，避免写空。
      if [ -n "${DC_LICENSE:-}" ]; then
        echo "export DC_LICENSE='$DC_LICENSE'"
      fi
      echo "cd $RABS/run/$wd"
      echo "\"$DC_LAUNCHER_REMOTE\" -f dc.tcl > run.log 2>&1"
    fi
    echo 'rc=$?'
    echo 'echo "RC=$rc" >> run.log'
    echo 'exit $rc'
  } > "$OUT/$wd/run.sh"
  chmod +x "$OUT/$wd/run.sh"
}
run_job(){ # wd label
  local wd=$1 label=$2
  gen_run_sh "$wd"
  # DRY 只生成物：return（不是 exit）——否则多作业阶段（blocks/hier/all）只生成第 1 个作业的
  # tcl，脚本却以 0 退出，看起来"dry-run 成功"（F9）。主流程在 submits 之后统一 dry_stop。
  if [ "$DRY" = 1 ]; then log "DRY: generated $OUT/$wd/dc.tcl and $OUT/$wd/run.sh (not submitted)"; return 0; fi
  # 记录该 wd 期望的文件表 sha（collect 时与 run.log 的 PROVENANCE 对账：不一致 = 远端读到
  # 的是上一轮文件表，本轮数字作废）。块级是去重子集，顶层是全表。
  local _flf="$OUT/$wd/filelist.f"; [ -f "$_flf" ] || _flf="$OUT/filelist.f"
  [ -f "$_flf" ] && printf '%s\t%s\n' "$wd" "$(sha256sum "$_flf" | awk '{print $1}')" \
    >> "$OUT/filelist_expected.tsv"
  # 远端 run/$wd 复用：先把上一轮产物挪进 prev/<ts>/，避免旧 report 被当成本轮结果
  ssh "$HOST" "p=\$RABS/run/$wd/prev/\$(date +%s); mkdir -p \$p && mv $RABS/run/$wd/report $RABS/run/$wd/netlist $RABS/run/$wd/run.log \$p/ 2>/dev/null; rm -f $RABS/run/$wd/.alive $RABS/run/$wd/.beat; mkdir -p $RABS/run/$wd/report $RABS/run/$wd/netlist" >/dev/null 2>&1
  rsync -a "$OUT/$wd/dc.tcl" "$HOST:$RABS/run/$wd/dc.tcl" >/dev/null || { log "rsync tcl failed"; return 3; }
  # 上一轮的 extra.tcl / early.tcl 必须清掉，否则本轮没传却会吃到旧实验约束。
  ssh "$HOST" "rm -f $RABS/run/$wd/extra.tcl $RABS/run/$wd/early.tcl" >/dev/null 2>&1
  if [ -n "$EARLY_TCL" ]; then
    [ -f "$EARLY_TCL" ] || { log "EARLY_TCL not found: $EARLY_TCL"; return 3; }
    rsync -a "$EARLY_TCL" "$HOST:$RABS/run/$wd/early.tcl" >/dev/null || { log "rsync early.tcl failed"; return 3; }
  fi
  if [ -f "$OUT/$wd/extra.tcl" ]; then
    rsync -a "$OUT/$wd/extra.tcl" "$HOST:$RABS/run/$wd/extra.tcl" >/dev/null \
      || { log "rsync extra.tcl failed"; return 3; }
  fi
  # P1：用户 SDC 上传；未给时把远端旧文件截断为 0 字节（tcl 侧按 size>0 判，不删文件）
  if [ -n "${SDC_FILE:-}" ] && [ -f "$SDC_FILE" ]; then
    rsync -a "$SDC_FILE" "$HOST:$RABS/run/$wd/user.sdc" >/dev/null \
      || { log "rsync user.sdc failed"; return 3; }
  else
    ssh "$HOST" ": > $RABS/run/$wd/user.sdc" >/dev/null 2>&1
  fi
  rsync -a "$OUT/$wd/run.sh" "$HOST:$RABS/run/$wd/run.sh" >/dev/null || { log "remote run.sh failed"; return 3; }
  if [ -n "$SEED_DDC" ]; then
    [ -f "$SEED_DDC" ] || { log "SEED_DDC not found: $SEED_DDC"; return 3; }
    ssh "$HOST" "mkdir -p $RABS/run/$wd/netlist" >/dev/null 2>&1
    rsync -a "$SEED_DDC" "$HOST:$RABS/run/$wd/netlist/$TOP.ddc" >/dev/null \
      || { log "rsync seed ddc failed"; return 3; }
    log "seed ddc: $SEED_DDC -> run/$wd/netlist/$TOP.ddc"
  fi
  local jid
  # 作业名带 AGENT_TAG，便于在 bjobs/bhist 里分辨“谁提交的”（LSF 同账号不区分属主，
  # 只能靠 -J 名称 + 本地登记表；禁止按名批量 bkill，见 timing_playbook §5）。
  local jname="${JOB_PREFIX:-openpif}_${AGENT_TAG:-$USER}_$label"
  # I-505：同名作业只许一个在飞。重投前若旧 job 仍在（RUN/PEND），两个 DC 进程会写同一
  # report/ 与 run.log，日志与 qor 互相覆盖 ⇒ 数字不可用（比"没数"更糟，2026-11-29 实测）。
  local inflight
  inflight=$(ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -u \$USER -w 2>/dev/null | awk -v n=$jname '\$3==\"RUN\"||\$3==\"PEND\"{if(\$7==n) print \$1}' | head -3" 2>/dev/null)
  if [ -n "$inflight" ]; then
    log "REJECT: 同名作业 $jname 仍在飞（$inflight）——同一 RUN_TAG 只许一个作业；先 bjobs 确认出队或换 RUN_TAG（I-505）"
    return 6
  fi
  # 主机选择（2026-12-01）：LSF 只按 slot/内存**容量**调度，不保证低负载或独占 ——
  # `-n N` 可能落到已跑几十个作业的机器（DC 因此报 UIO-231 降核）。
  #   DC_LSF_EXTRA  追加任意 bsub 参数（如 "-m n01" 锁定空闲节点）
  #   DC_MC>0       自动加 `-x`（独占）与 `-R 'order[r15s]'`（优先低负载主机），保证真拿到核
  # 默认总是优先低负载主机（多核默认开 ⇒ 必须避免落到忙节点）
  # rhel8 队列不接受 EXCLUSIVE（-x 被拒）；需独占请用 DC_LSF_EXTRA 指定支持排他的队列
  _extra="-R order[r15s] ${DC_LSF_EXTRA:-}"
  # 2026-12-04：可选 wall-clock 上限（LSF `-W HH:MM`）。20 h 级误提交曾占满 8 slot 两天；
  # 全核 compile 建议 DC_WALL=20:00。
  [ -n "${DC_WALL:-}" ] && _extra="$_extra -W $DC_WALL"
  jid=$(ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bsub -q $QUEUE -n $N -R 'span[hosts=1]' -R 'rusage[mem=$MEM]' $_extra -cwd $RABS/run/$wd -J $jname ./run.sh" 2>&1 | sed -n 's/Job <\([0-9]*\)>.*/\1/p')
  [ -z "$jid" ] && { log "bsub failed ($wd)"; return 3; }
  # 登记表（追加，flock 串行）：jobid / agent / run_tag / stage / cwd / 时间
  {
    flock 8
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$jid" "${AGENT_TAG:-$USER}" "${RUN_TAG:-none}" "$STAGE" "$wd" "$(date -Iseconds)" \
      >> "${DC_JOB_REGISTRY:-logs/synth/dc_jobs.tsv}"
  } 8>>"${DC_JOB_REGISTRY:-logs/synth/dc_jobs.tsv}.lock"
  echo "$jid $wd" >> "$OUT/jobs.txt"
  log "submitted $label job=$jid ($wd)"
}

# ---- 作业判活 / 结束判定（2026-12-07 重写）----------------------------------
# @spec-why 旧实现把 `bjobs -noheader <id>` 的**一次空返回**当成"作业已结束"：
#   LSF 查询抖动 / ssh 瞬时失败 / 刚出队时索引未更新都会返回空 ⇒ 立即 collect，
#   rsync 到的是**上一轮** run.log（McTest mc-s2 job 605426：提交后立刻打印 done，
#   日志还是 max_cores=1 / 426 s 那一轮的旧内容，8 核作业 2 min 后才真正结束）。
#   同一个误判也存在于看门狗（st 空 → `continue` → running=0 → break）。
# 新判据按证据强度分层，一次远程探针取回全部字段：
#   A：`bjobs <id>` 有记录                ⇒ 活动作业，按状态判活/终态
#   B：`bjobs -a <id>` 有记录              ⇒ 真结束（DONE/EXIT，含被 bkill 的）
#   C：两条查询都空（记录被清/查询抖动）    ⇒ **不能单独判结束**；还需
#        连续 WAIT_EMPTY_N 次（默认 3×15 s）都为空 **且** run.sh 心跳（.beat）已死
#   X：探针本身没跑起来（ssh/probe 失败）    ⇒ 永远不据此结束，只等
# 注意：run.log mtime 不能拿"绝对年龄"判活——exec host 与登录节点时钟实测差 5~8 min
#   （2026-12-07 job 606680：run.log mtime 10:06，提交/结束在 10:13/10:18），
#   所以心跳只比较「两次探针之间 mtime 是否前进」，不比当前时刻。
job_state(){ # <jobid> <wd> ⇒ JS_CLASS JS_STATUS JS_ALIVE JS_RC JS_MTIME JS_MC JS_BEAT
  local j=$1 wd=$2 out ok
  ensure_probe
  out=$(ssh -n "$HOST" "$REMOTE_PROBE $j $RABS/run/$wd" 2>/dev/null)
  ok=""; JS_CLASS=""; JS_STATUS=""; JS_ALIVE=""; JS_RC=""; JS_MTIME=""; JS_MC=""; JS_BEAT=0
  IFS='|' read -r ok JS_CLASS JS_STATUS JS_ALIVE JS_RC JS_MTIME JS_MC JS_BEAT <<<"$out"
  if [ "${ok:-}" != OK ]; then
    JS_CLASS=X; JS_STATUS=X; JS_ALIVE=0; JS_RC=0; JS_MTIME=0; JS_MC=-; JS_BEAT=0
    return 0
  fi
  case "${JS_CLASS:-}" in A|B|C) ;; *) JS_CLASS=X ;; esac
  [ -n "${JS_STATUS:-}" ] || JS_STATUS=-
  case "${JS_ALIVE:-}" in 1) JS_ALIVE=1 ;; *) JS_ALIVE=0 ;; esac
  case "${JS_RC:-}" in 1) JS_RC=1 ;; *) JS_RC=0 ;; esac
  case "${JS_MTIME:-}" in ''|*[!0-9]*) JS_MTIME=0 ;; esac
  case "${JS_BEAT:-}" in ''|*[!0-9]*) JS_BEAT=0 ;; esac
  [ -n "${JS_MC:-}" ] || JS_MC=-
  return 0
}
# 心跳判活：**不比较绝对时间**（exec host 与登录节点时钟可差数分钟，相对 mtime 判年龄必然出错）。
# 只认 .beat 的 mtime 是否在两次探针之间前进；连续 BEAT_DEAD_N 次不前进 ⇒ 视为已死。
# 文件消失（cleanup 跑过）⇒ 立即判死（_BEAT_N=99）。
declare -A _BEAT_LAST=() _BEAT_N=()
BEAT_DEAD_N=${BEAT_DEAD_N:-6}
beat_alive(){ # <jobid> ⇒ 设 CALIVE=1/0（必须同 shell 调用：状态在数组里累积）
  local j=$1 b=${JS_BEAT:-0}
  if [ "$b" = 0 ]; then _BEAT_N[$j]=99; CALIVE=0; return 0; fi
  if [ "${_BEAT_LAST[$j]:-}" = "$b" ]; then
    _BEAT_N[$j]=$(( ${_BEAT_N[$j]:-0} + 1 ))
  else
    _BEAT_LAST[$j]=$b; _BEAT_N[$j]=0
  fi
  if [ "${_BEAT_N[$j]:-0}" -ge "$BEAT_DEAD_N" ]; then CALIVE=0; else CALIVE=1; fi
  return 0
}
job_settled(){ # <empty_n> <beat_alive>：按 job_state 结果判是否结束
  case "${JS_CLASS:-X}" in
    A|B)
      case "${JS_STATUS:-}" in
        RUN*|PEND*|PSUSP*|USUSP*|SSUSP*|PROV*|WAIT*|UNKWN*) return 1 ;;
        *) return 0 ;;
      esac ;;
    C)
      # 记录查不到：必须连续 WAIT_EMPTY_N 次为空 **且** 心跳已死（文件消失/停止前进）才判结束
      if [ "${2:-1}" = 0 ] && [ "${1:-0}" -ge "$WAIT_EMPTY_N" ]; then
        return 0
      fi
      return 1 ;;
    *) return 1 ;;   # X：探针失败，绝不据此结束
  esac
}
record_job_settle(){ # <jobid> <wd> <beat_alive>：落证据（结束方式 + run.log 时代 + max_cores）
  printf '%s\t%s\t%s\t%s\tbeat=%s\talive=%s\trc_seen=%s\tlog_mtime=%s\tmax_cores=%s\t%s\n' \
    "$1" "$2" "${JS_CLASS:-?}" "${JS_STATUS:-?}" "${JS_BEAT:-0}" "${JS_ALIVE:-0}" "${JS_RC:-0}" \
    "${JS_MTIME:-0}" "${JS_MC:--}" "$(date -Iseconds)" >> "$OUT/job_status.tsv"
  log "settled job $1 ($2): cls=${JS_CLASS} st=${JS_STATUS} beat=${JS_BEAT} alive=${JS_ALIVE} rc_seen=${JS_RC} log_mtime=${JS_MTIME} max_cores=${JS_MC}"
  [ "${JS_RC:-0}" = 1 ] || \
    log "WARN: job $1 ($2) 结束但 run.log 无 RC= 行（log_mtime=${JS_MTIME}；被 bkill 或日志是旧的）"
  return 0
}

wait_jobs(){
  local j wd start empty calive
  ensure_helpers
  start=$(date +%s)
  while read -r j wd; do
    [ -n "$j" ] || continue
    log "wait job $j ($wd)"
    empty=0
    while :; do
      job_state "$j" "$wd"
      case "$JS_CLASS" in
        C) empty=$(( empty + 1 )) ;;
        A|B) empty=0 ;;
      esac
      beat_alive "$j"; calive=$CALIVE
      if job_settled "$empty" "$calive"; then
        record_job_settle "$j" "$wd" "$calive"; break
      fi
      case "$JS_CLASS" in
        C) sleep "$WAIT_EMPTY_SLEEP" ;;
        X) log "WARN: job $j 状态探针失败（ssh/$REMOTE_PROBE 无输出）——继续等，不据此结束"
           sleep "$WAIT_EMPTY_SLEEP" ;;
        *) sleep 20 ;;
      esac
    done
    ssh -n "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bhist -l $j" > "$OUT/job_$j.hist" 2>/dev/null || true
  done < "$OUT/jobs.txt"
}

wait_jobs_watch(){
  # 判活：**CPU time 增长** 优先，run.log mtime 只作辅助。
  # DC 的 `Beginning Mapping Optimizations (Ultra High effort)` 可以对 30+ min 不写日志，
  # 但 `bjobs -l` 的 CPU time 一直在涨（2026-11-26 Blk05 实测 lsu/issue 被判挂死）。
  local start j wd st rnow rmt cpu killed_list="" quick calive
  local -A last_cpu=() last_prog=() last_rmt=() stuck_n=() empty_n=() settled=()
  local -A best_sl=() t_best=() last_ep=() sl_n=()
  ensure_helpers
  # @spec-why start 取不到时旧实现按 0 计 ⇒ `rnow - 0 ≈ 1.7e9 ≫ DEADLINE` 恒真，
  #   一旦连续 WD_STUCK_N 次无进展就当"DEADLINE reached"把慢作业 bkill（I-253 复发）。
  start=$(ssh -n "$HOST" 'date +%s' 2>/dev/null)
  case "${start:-}" in
    ''|*[!0-9]*)
      start=$(date +%s)
      log "WARN: 远端 date 取不到 ⇒ DEADLINE/无进展判据改用本地时钟（elapsed 会与远端有偏差）" ;;
  esac
  while :; do
    local running=0
    quick=0
    while read -r j wd; do
      [ -n "$j" ] || continue
      case " $killed_list " in *" $j "*) continue ;; esac
      [ -n "${settled[$j]:-}" ] && continue
      job_state "$j" "$wd"
      st=$JS_STATUS
      if [ "$JS_CLASS" = C ]; then
        empty_n[$j]=$(( ${empty_n[$j]:-0} + 1 ))
      else
        empty_n[$j]=0
      fi
      beat_alive "$j"; calive=$CALIVE
      if job_settled "${empty_n[$j]:-0}" "$calive"; then
        settled[$j]=1
        record_job_settle "$j" "$wd" "$calive"
        continue
      fi
      running=1
      if [ "$JS_CLASS" = C ]; then quick=1; continue; fi    # 记录缺失：无状态/CPU 可判，只等
      if [ "$JS_CLASS" = X ]; then
        quick=1
        log "WARN: job $j 状态探针失败（ssh/$REMOTE_PROBE 无输出）——继续等，不据此结束"
        continue
      fi
      case "$st" in PEND*|PSUSP*|USUSP*|SSUSP*|PROV*|WAIT*) continue ;; esac
      # 三个探针分三次 ssh 取（拼多行 ssh 会在 stat/awk 任一失败时错行，实测导致
      # cpu/rmt 全空、watchdog 2h 后误杀 lsu 作业 —— I-253）。取不到一律记为"未知"。
      rnow=$(ssh -n "$HOST" 'date +%s' 2>/dev/null)
      rmt=$(ssh -n "$HOST" "stat -c %Y $RABS/run/$wd/run.log 2>/dev/null" 2>/dev/null)
      cpu=$(ssh -n "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -l $j 2>/dev/null | awk -F'is ' '/CPU time used is/{print \$2+0}' | head -1" 2>/dev/null)
      rnow=${rnow:-0}; rmt=${rmt:-0}; cpu=${cpu:-}
      # 统一时钟域：rnow/rmt 都来自**远端**（stat 与 date 在同一台登录节点），cpu 是无量纲秒。
      # 旧实现把 last_prog 初始化为远端 start、又拿 rmt（远端 mtime）与它混比，随后
      # `rnow - prog` 跨越 exec host/登录节点的时钟差（本文件自述 5~8 min）⇒ 误判。
      case "${rnow:-}" in ''|*[!0-9]*) rnow=0 ;; esac
      case "${rmt:-}"  in ''|*[!0-9]*) rmt=0 ;; esac
      local prog=${last_prog[$j]:-$start}
      local progressed=0
      if [ "$rmt" -gt "${last_rmt[$j]:-0}" ] 2>/dev/null; then progressed=1; fi
      if [ -n "$cpu" ] && [ "$cpu" -gt "${last_cpu[$j]:--1}" ] 2>/dev/null; then progressed=1; fi
      # prog 只在**有进展**时推进到 rnow（远端时钟域），保证 `rnow - prog` 同域。
      [ "$progressed" = 1 ] && [ "$rnow" -gt 0 ] && prog=$rnow
      last_cpu[$j]=${cpu:--1}; last_rmt[$j]=$rmt; last_prog[$j]=$prog
      if [ "$progressed" = 1 ]; then stuck_n[$j]=0; else stuck_n[$j]=$(( ${stuck_n[$j]:-0} + 1 )); fi
      if [ "$rnow" -gt 0 ] && [ $(( rnow - start )) -ge "$DEADLINE" ]; then
        local verdict="DEADLINE ${DEADLINE}s reached cpu=${cpu:-?}s st=$st stuck=${stuck_n[$j]:-0}"
        local probes_ok_dl=1
        [ "$rmt" -gt 0 ] 2>/dev/null || [ -n "$cpu" ] || probes_ok_dl=0
        if [ "$DC_WATCHDOG_KILL" = 1 ] && [ "${stuck_n[$j]:-0}" -ge "$WD_STUCK_N" ] \
           && [ "$probes_ok_dl" = 1 ]; then
          log "watchdog: $verdict -> bkill $j ($wd)"
          ssh -n "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -l $j" > "$OUT/wd_$j.bjobs" 2>/dev/null || true
          ssh -n "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bkill $j" >/dev/null 2>&1
          killed_list="$killed_list $j"; continue
        else
          WD_ALERTS="${WD_ALERTS}${j}\tDEADLINE\t${verdict}"$'\n'
        fi
      fi
      # ---- 时序平台检测：WNS 长时间不再改善 ⇒ 结构性问题，升级为 RTL 修改 ----
      # DC 表头是 “WORST NEG SLACK”：打印的是**违例幅度**（正值），且单位随流程不同
      # （有的块 ns：0.11；有的块 ps：33.00）。这里统一折算成 ps 再判。
      # 只有“有 endpoint + 幅度 > 1 ps”的样本才算有效违例样本；MET 后只做面积优化、
      # endpoint 为空或幅度≈0 的阶段不参与判定（否则会把已收敛作业误杀）。
      if [ "$DC_PLATEAU_ENABLE" = 1 ]; then
        local _pl _el _sl _ep _es _ps _viol
        _pl=$(ssh -n "$HOST" "awk '/^[ \t]*[0-9]+:[0-9][0-9]:[0-9][0-9]/{el=\$1; sl=\$3; ep=\$6} END{if(el!=\"\") print el, sl, ep}' $RABS/run/$wd/run.log 2>/dev/null" 2>/dev/null)
        if [ -n "$_pl" ]; then
          read -r _el _sl _ep <<< "$_pl"
          case "$_el" in
            *:*:*) _es=$(printf '%s' "$_el" | awk -F: '{print $1*3600+$2*60+$3}') ;;
            *) _es=0 ;;
          esac
          # 单位取 DC 自己写的 report/units.rpt（ns/ps/fs），不再猜数值量级
          _unit=$(ssh -n "$HOST" "awk '/Time_unit/{print \$NF; exit}' $RABS/run/$wd/report/units.rpt 2>/dev/null | tr -d '()' | sed 's/^Second//'" 2>/dev/null)
          # 老作业的 units.rpt 可能是 N/A（无库单元）⇒ 无法确定单位，按安全策略跳过判定
          _mul=""
          case "${_unit:-}" in
            ps) _mul=1 ;;
            fs) _mul=0.001 ;;
            ns) _mul=1000 ;;
            *)  log "plateau: units.rpt 缺失/单位不可解析（'${_unit:-}'）⇒ 跳过平台判定，不开票" ;;
          esac
          _ps=""
          [ -n "$_mul" ] && _ps=$(awk -v v="$_sl" -v m="$_mul" 'BEGIN{ printf "%.4f", (v+0)*m }' 2>/dev/null)
          _viol=$(awk -v v="${_ps:-0}" 'BEGIN{exit !(v > 1)}' 2>/dev/null; echo $?)
          if [ "${_es:-0}" -gt 0 ] 2>/dev/null && [ -n "$_ps" ] && [ "${_viol:-1}" = 0 ] && [ -n "$_ep" ]; then
            sl_n[$j]=$(( ${sl_n[$j]:-0} + 1 ))
            last_ep[$j]="$_ep"
            if [ -z "${best_sl[$j]:-}" ]; then
              best_sl[$j]="$_ps"; t_best[$j]="$_es"
            elif awk -v a="$_ps" -v b="${best_sl[$j]}" -v th="$DC_PLATEAU_PS" 'BEGIN{exit !(b-a >= th)}'; then
              best_sl[$j]="$_ps"; t_best[$j]="$_es"
            fi
            if [ "${_es:-0}" -ge "$DC_PLATEAU_MIN" ] 2>/dev/null \
               && [ "${sl_n[$j]:-0}" -ge 3 ] 2>/dev/null \
               && [ $(( _es - ${t_best[$j]:-0} )) -ge "$DC_PLATEAU_WIN" ] 2>/dev/null; then
              local _slps_neg _best_neg _tic _led _blk
              _slps_neg=$(awk -v v="$_ps" 'BEGIN{printf "%.2f", -v}')
              _best_neg=$(awk -v v="${best_sl[$j]:-0}" 'BEGIN{printf "%.2f", -v}')
              _tic="RTL-FIX\tjob=$j\tworkdir=$wd\tendpoint=${last_ep[$j]:-?}\tslack_ps=$_slps_neg\tbest_ps=$_best_neg\telapsed=$_el\twindow=${DC_PLATEAU_WIN}s"
              log "plateau: 违例幅度在 ${DC_PLATEAU_WIN}s 内改善 < ${DC_PLATEAU_PS} ps（endpoint=${last_ep[$j]:-?}, slack=$_slps_neg ps）⇒ logic level 过高，先改 RTL 结构，停止继续优化"
              printf '%b\n' "$_tic" >> "$OUT/rtl_fix_tickets.tsv"
              _led="$ROOT/reports/experiment/needs_rtl_fix.tsv"
              [ -f "$_led" ] || printf 'date\tblock\tworkdir\tendpoint\tslack_ps\tbest_ps\telapsed_s\tsource\n' >> "$_led"
              _blk="${wd#blk_}"; _blk="${_blk%%_*}"
              printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\tdc_plateau\n' \
                "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_blk" "$wd" "${last_ep[$j]:-?}" "$_slps_neg" "$_best_neg" "$_es" >> "$_led"
              if [ "$DC_PLATEAU_KILL" = 1 ]; then
                ssh -n "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -l $j" > "$OUT/wd_$j.bjobs" 2>/dev/null || true
                ssh -n "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bkill $j" >/dev/null 2>&1
                log "plateau: bkill $j ($wd) — 请改 RTL 关键路径后重跑"
                killed_list="$killed_list $j"
                continue
              fi
            fi
          fi
        fi
      fi

      # PEND/挂起态不适用"无进展"判据（排队本身没有 CPU time 也没有新日志）
      case "$st" in
        PEND*|PSUSP*|USUSP*|SSUSP*) : ;;
        *) # 两个探针任一"未知/为空"时不判无进展（I-253：取不到值 ≠ 没进展）
        local probes_ok=1
        [ "$rmt" -gt 0 ] 2>/dev/null || [ -n "$cpu" ] || probes_ok=0
        if [ "$probes_ok" = 1 ] && [ "${stuck_n[$j]:-0}" -ge "$WD_STUCK_N" ] \
           && [ $(( rnow - prog )) -ge "$PROGRESS_TIMEOUT" ]; then
        local verdict="stuck ${stuck_n[$j]:-0}x (>=${WD_STUCK_N}) cpu=${cpu:-?}s run.log=${rmt}s"
        if [ "$DC_WATCHDOG_KILL" = 1 ]; then
          log "watchdog: $verdict -> bkill $j ($wd)"
          ssh -n "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -l $j" > "$OUT/wd_$j.bjobs" 2>/dev/null || true
          ssh -n "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bkill $j" >/dev/null 2>&1
          killed_list="$killed_list $j"; continue
        else
          WD_ALERTS="${WD_ALERTS}${j}\tNO_PROGRESS\t${verdict}"$'\n'
        fi
        fi ;;
      esac
    done < "$OUT/jobs.txt"
    [ "$running" = 0 ] && break
    if [ "$quick" = 1 ]; then sleep "$WAIT_EMPTY_SLEEP"; else sleep 60; fi
  done
  for j in $(awk '{print $1}' "$OUT/jobs.txt"); do
    ssh -n "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bhist -l $j" > "$OUT/job_$j.hist" 2>/dev/null || true
  done
  [ -n "$killed_list" ] && echo "KILLED:$killed_list" >> "$OUT/watchdog.txt"
  [ -s "$OUT/rtl_fix_tickets.tsv" ] && log "plateau: $(wc -l < "$OUT/rtl_fix_tickets.tsv") 条 RTL 修复工单 -> $OUT/rtl_fix_tickets.tsv"
  if [ -n "$WD_ALERTS" ]; then
    printf '%b' "$WD_ALERTS" >> "$OUT/watchdog_alerts.tsv"
    log "watchdog: 记录 $(printf '%b' "$WD_ALERTS" | wc -l) 条告警到 $OUT/watchdog_alerts.tsv（未 kill；DC_WATCHDOG_KILL=1 才 kill）"
  fi
  return 0
}
collect(){
  local w wd _exp _got
  for w in "$OUT"/*/; do
    wd=$(basename "$w"); [ -f "$w/dc.tcl" ] || continue
    # 报告目录可能确实不存在（link 阶段只有部分报告）⇒ 只告警；run.log 缺失是「作业从未
    # 产生本轮产物」的硬错误，必须可见（旧实现把三处 rsync 全 2>/dev/null 静默）。
    rsync -a "$HOST:$RABS/run/$wd/report/" "$w/report/" >/dev/null 2>&1 \
      || log "WARN: collect $wd/report failed（$HOST:$RABS/run/$wd/report 不可读）"
    rsync -a "$HOST:$RABS/run/$wd/netlist/" "$w/netlist/" >/dev/null 2>&1 \
      || log "WARN: collect $wd/netlist failed"
    if ! rsync -a "$HOST:$RABS/run/$wd/run.log" "$w/run.log" >/dev/null; then
      log "ERROR: collect $wd/run.log failed（作业可能从未启动，或远端 run/$wd 被清理）"
      COLLECT_FAIL=1
    fi
    # 归一代自检（2026-12-07）：run.sh 结束前一定往 run.log 尾部写 RC=。缺这行说明
    # 收到的不是本轮产物（旧 run.log / 作业被 bkill 在写 RC 之前）——必须让它可见。
    if [ -f "$w/run.log" ] && ! tail -c 4096 "$w/run.log" 2>/dev/null | grep -q '^RC='; then
      log "WARN: collect $wd/run.log 无 RC= 行（可能不是本轮产物；查 job_status.tsv 与远端 prev/）"
    fi
    # 输入对账（F1）：run.log 的 PROVENANCE.filelist_sha 必须等于本轮提交时的文件表 sha。
    # 不等 ⇒ 远端读的是上一轮同名文件表（rsync 曾失败/被覆盖）⇒ 该 wd 的数字作废。
    _exp=$(awk -F'\t' -v w="$wd" '$1==w{print $2; exit}' "$OUT/filelist_expected.tsv" 2>/dev/null)
    _got=$(grep -o 'filelist_sha=[0-9a-fA-F]\{8,\}' "$w/run.log" 2>/dev/null | head -1 | cut -d= -f2)
    if [ -n "$_exp" ] && [ -n "$_got" ] && [ "$_exp" != "$_got" ]; then
      log "ERROR: $wd 输入对账失败：run.log filelist_sha=${_got:0:16} != 提交时 ${_exp:0:16}（远端读了别的文件表）"
      FL_SHA_BAD=1
    fi
  done
  return 0
}

# ---- 主流程 ------------------------------------------------------------------
print_block_baseline
# DRY：只生成 tcl/run.sh，不 wait/collect/publish（也不提交）；收尾在 FAIL 门之前统一 exit 0。
# @spec-why 旧的 DRY 在 run_job 内部 `exit 0` ⇒ blocks/hier/all 只生成第 1 个作业的 tcl，
#   脚本却以 0 退出 ⇒ "dry-run 成功"掩盖了 --blocks 拼写、families 缺失等错误（F9）。
dry_skip(){ [ "${DRY:-0}" = 1 ] && { log "DRY: skip wait/collect ($1)"; return 0; }; return 1; }
dry_stop(){ [ "${DRY:-0}" = 1 ] && { log "DRY: 生成物在 $OUT（$(ls -d "$OUT"/*/ 2>/dev/null | wc -l) 个 wd），未提交"; exit 0; }; return 0; }
case "$STAGE" in
  link)
    gen_tcl top_link "$TOP" link "$REMOTE_FL" || exit $?
    run_job top_link openpif_link || exit $?
    if dry_skip link; then :; else wait_jobs; collect; fi ;;
  compile|incr|incr_ddc)
    # 全核 compile 是 20 h 级作业（2026-12-01 用户优先级：只做 2.5 GHz + score）
    # ⇒ 必须显式 ALLOW_FULL_CORE=1 才允许，防止重投脚本/agent 误发（`531190` 事故）。
    if [ "${ALLOW_FULL_CORE:-0}" != "1" ]; then
      log "REFUSE: 全核 '$STAGE' 需显式 ALLOW_FULL_CORE=1（20 h 级，会占满 8 slot）；当前优先级是块级矩阵与两轨 A/B"
      exit 2
    fi
    _wd=$WD_COMPILE; case "$STAGE" in incr|incr_ddc) _wd="top_$STAGE";; esac
    gen_tcl "$_wd" "$TOP" "$STAGE" "$REMOTE_FL" || exit $?
    run_job "$_wd" "openpif_$STAGE" || exit $?
    if dry_skip "$STAGE"; then :; else wait_jobs_watch; collect; fi ;;
  hier)
    [ -z "$BLOCKS" ] && { log "--stage hier needs --blocks \"<dir>:<top> ...\" (先跑 --stage blocks 出块 ddc)"; exit 2; }
    gen_tcl "$WD_HIER" "$TOP" hier "$REMOTE_FL" || exit $?
    run_job "$WD_HIER" openpif_hier || exit $?
    if dry_skip hier; then :; else wait_jobs_watch; collect; fi ;;
  blocks)
    [ -z "$BLOCKS" ] && { log "--stage blocks needs --blocks"; exit 2; }
    case "$BLK_MODE" in link|compile) ;; *) log "BLK_MODE must be link|compile (got '$BLK_MODE')"; exit 2 ;; esac
    for spec in $BLOCKS; do
      case "$spec" in
        *:*) b=${spec%%:*}; btop=${spec#*:} ;;
        *)   log "block spec '$spec' must be dir:top (e.g. lsu:openpif_lsu)"; exit 2 ;;
      esac
      [ -n "$b" ] && [ -n "$btop" ] || { log "block spec '$spec' has empty dir/top"; exit 2; }
      case "$btop" in
        openpif_*) ;;
        *) log "block '$spec' must use a full openpif_* top (got '$btop')"; exit 2 ;;
      esac
      [ -d "rtl/$b" ] || { log "block dir 'rtl/$b' does not exist"; exit 2; }
      # 远端 blocks 目录按 RUN_TAG 隔离：否则两个 agent 的同一 block 作业会共享
      # run/blk_<b>（run_job 会把在飞 report 挪进 prev/，结果互相污染；2026-11-26 实测）。
      # I-499：同一 dir 多块（如 issue:openpif_issue_top issue:openpif_issue_select）会共用
      # blk_<dir> 而互相覆盖 dc.tcl（2026-11-29 实测：6 块一次提交 2 min 内全部被撤）。
      # ⇒ 目录名与作业名都带上 top 的去前缀短名，保证"一块一目录一作业名"。
      bshort=${btop#openpif_}
      bwd="blk_${b}_${bshort}${RUN_TAG:+_$RUN_TAG}"
      mkdir -p "$OUT/$bwd"
      # 块级核数按该块规模选（≤20k→2、≤100k→4、>100k→8）；必须在 gen_tcl/run_job 之前，
      # 因为 -n 与 run.sh 里的 DC_MC 都在那里取当前值。
      apply_scale_cores "$btop" "$bshort"
      # 全量文件表：只 elaborate 该块 top，其余文件仅 analyze。
      # 早前按目录过滤会漏掉 rtl/mem 的 SRAM wrapper 与 stub，导致未解析黑盒。
      awk 'NF && !seen[$0]++' "$OUT/filelist.f" > "$OUT/$bwd/filelist.f"
      # 块级文件表 rsync 同样必须检查：失败时远端沿用上一轮 ${bwd}.f（同 F1 的静默错数据）。
      rsync -a "$OUT/$bwd/filelist.f" "$HOST:$RABS/src/${bwd}.f" >/dev/null \
        || { log "rsync block filelist failed（$bwd）；远端会沿用上一轮 ${bwd}.f"; exit 3; }
      gen_tcl "$bwd" "$btop" "$BLK_MODE" "${bwd}.f" || exit $?
      run_job "$bwd" "qy_${b}_${bshort}" || exit $?
    done
    dry_stop
    if [ "$BLK_MODE" = compile ]; then wait_jobs_watch; else wait_jobs; fi
    collect ;;
  all)
    gen_tcl top_link "$TOP" link "$REMOTE_FL" || exit $?
    run_job top_link openpif_link || exit $?
    if dry_skip "all/link"; then :; else wait_jobs; collect; fi
    gen_tcl "$WD_COMPILE" "$TOP" compile "$REMOTE_FL" || exit $?
    run_job "$WD_COMPILE" openpif_compile || exit $?
    if dry_skip "all/compile"; then :; else wait_jobs; collect; fi ;;
  *) log "bad --stage $STAGE"; exit 2 ;;
esac
# DRY 收尾：只生成物，不判 FAIL、不 publish（没有 run.log 可判）。
dry_stop

# ---- 失败门控：dc_shell 常以 0 退出，必须按日志判定 ------------------------
FAIL=0
for d in "$OUT"/*/; do
  [ -f "$d/run.log" ] || continue
  # 只认真正的失败：Error 行 / 致命 elab / 未解析引用 / 非零 RC。
  # VER-nnn 本身是警告前缀，只有出现在 "Error:" 行里才算失败（例如 DC 对
  # "先用后声明" 报 `Error: ... (VER-956)`，而 VCS 只给 IPDW 告警）。
  # ELAB-320（analyze 产物 .pvl 缺失）+ LINK-n（Unable to resolve reference）
  # 必须算失败：dc_shell 常以 RC=0 放过半残 elaborate，模块会从设计里静默消失。
  # 2026-11-24 实测：fetch_pipe 因 VER-956 未 analyze，结果只是 ELAB-320/LINK-5。
  # 2026-12-01：`VER-956` **不豁免**——它意味某模块未 analyze 成功（下游可能空模块进网表）。
  # 已将 `ecc_report.sv` 的声明顺序 bug 真修（调试块后移，DC link 实测 VER-956=0）⇒ 恢复严格判据。
  # 2026-12-03：ERROR-HIER 必须锚到行首——生成的 tcl 里 `puts "ERROR-HIER: ..."` 会被
  # dc_shell 回显到 run.log（缩进原样），宽匹配会把**每条**块级 run 误判成 FAIL（DecSv 实测）。
  if awk '/^[[:space:]]*(Error:|%Error)/ || /ELAB-320|UID-4:|UID-341|LINK-[0-9]+:|^ERROR-HIER:/ || /^RC=[1-9][0-9]*$/{f=1} END{exit !f}' "$d/run.log"; then
    log "FAIL in $(basename "$d")"; FAIL=1
  fi
  # 精确判据：只认「Error:」开头的行、latch 推断、组合环；报告里的 "0 errors" 统计行不算。
  if [ -f "$d/report/check_design.rpt" ] && hits=$(awk '/^[[:space:]]*Error:/ || /latch inferred/ || /combinational loop is formed|Loop detected/{print NR": "$0}' "$d/report/check_design.rpt") && [ -n "$hits" ]; then
    log "check_design issues in $(basename "$d")"
    printf '%s\n' "$hits" | head -5 | sed 's/^/    /' >&2
    FAIL=1
  fi
done

# ---- 产物完整性（F4）：每个已提交的 wd 都必须有本轮 run.log 与关键报告 -----------
# @spec-why 旧实现只扫「已存在的 run.log」：rsync 断链 / 远端 run/<wd> 被清 / LSF 丢弃作业时
#   一条 run.log 都没有 ⇒ FAIL=0，publish_qor 找不到 wd 直接 return 0，脚本打印 done 并 exit 0。
#   调用方（synth_flow 的 `|| die`、agent 看退出码）会把「零产物」当成功。
for wd in $(awk '{print $2}' "$OUT/jobs.txt" 2>/dev/null | sort -u); do
  d="$OUT/$wd"
  if [ ! -s "$d/run.log" ]; then
    log "MISSING $wd/run.log（作业未启动或未回收；看 job_status.tsv / 远端 run/$wd）"
    FAIL=1
    continue
  fi
  # link 型作业（顶层 link / BLK_MODE=link）只写 *_precompile.rpt；compile 型必须有 qor.rpt。
  # 判据按 **wd** 而不是按 STAGE：`--stage all` 会同时提交 top_link 与 top_compile。
  case "$wd" in
    top_link) [ -s "$d/report/qor.rpt" ] || [ -s "$d/report/area_precompile.rpt" ] \
                || { log "MISSING $wd/report/{qor,area_precompile}.rpt"; FAIL=1; } ;;
    *)
      if [ "$STAGE" = blocks ] && [ "${BLK_MODE:-compile}" = link ]; then
        [ -s "$d/report/qor.rpt" ] || [ -s "$d/report/area_precompile.rpt" ] \
          || { log "MISSING $wd/report/{qor,area_precompile}.rpt"; FAIL=1; }
      else
        [ -s "$d/report/qor.rpt" ] || { log "MISSING $wd/report/qor.rpt"; FAIL=1; }
      fi ;;
  esac
done
[ -n "${COLLECT_FAIL:-}" ] && { log "FAIL: collect 未能回收全部产物"; FAIL=1; }
[ -n "${FL_SHA_BAD:-}" ] && { log "FAIL: 有 wd 的输入文件表对账失败（编的不是本轮文件表）"; FAIL=1; }

# ---- QoR 汇总：dc_qor.json + netlist.v --------------------------------------
# 验收口径：compile/incr 成功后 $OUT/dc_qor.json 的 valid=true，且 $OUT/netlist.v
# 非空（取自 netlist/<top>.syn.v）。link 阶段只有 check/area，valid 恒 false。
publish_qor(){
  local w wd="" nl="" stage_dir
  for w in "$WD_COMPILE" "$WD_HIER" top_compile top_incr top_incr_ddc top_link top_hier; do
    [ -f "$OUT/$w/run.log" ] && { wd=$w; break; }
  done
  if [ -z "$wd" ]; then
    for w in "$OUT"/blk_*/; do
      [ -f "$w/run.log" ] && { wd=$(basename "$w"); break; }
    done
  fi
  [ -n "$wd" ] || { log "ERROR: publish: $OUT 下没有任何 run.log ⇒ 不产出 dc_qor.json"; PUBLISH_FAIL=1; return 0; }
  stage_dir=$OUT/$wd
  # blocks 阶段不发布顶层 netlist.v：多块时这里只会拿到「第一个有 run.log 的块」，下游按顶层
  # 口径读会张冠李戴（dc_qor 的 netlist 字段已改为 null + netlist_not_published warn）。
  if [ "$STAGE" != blocks ]; then
    for nl in "$stage_dir"/netlist/*.syn.v "$stage_dir"/netlist/*.v; do
      [ -s "$nl" ] && { cp -f "$nl" "$OUT/netlist.v"; break; }
    done
  fi
  python3 - "$OUT" "$wd" "$TOP" "$STAGE" <<'PY'
import glob, json, os, re, sys, time
out, wd, top, stage = sys.argv[1:5]
d = os.path.join(out, wd)
log = os.path.join(d, "run.log")
def rd(p):
    return open(p, encoding="utf-8", errors="replace").read() if os.path.isfile(p) else ""

def _sha(path):
    # 脚本自身 sha（用于检测"运行期被就地改写"⇒ 该结果作废）
    import hashlib
    try:
        return hashlib.sha256(open(path, "rb").read()).hexdigest()
    except Exception:
        return None

txt = rd(log)
rep = ""
# link 阶段只写 *_precompile.rpt（area/timing 的 compile 版不存在）⇒ 必须一起读，
# 否则 stage=link 的 area/cells/loops 全是 None（2026-12-08 实测：l2 link 出 area=None）。
for r in ("area.rpt", "area_hier.rpt", "timing.rpt", "qor.rpt",
          "area_precompile.rpt", "area_hier_precompile.rpt", "timing_precompile.rpt"):
    rep += rd(os.path.join(d, "report", r))
all_txt = txt + "\n" + rep
rc = None
m = re.findall(r"^RC=(\d+)\s*$", txt, re.M)
if m:
    rc = int(m[-1])
errs = [l.strip() for l in txt.splitlines()
        if re.match(r"^(Error:|%Error|VER-\d+:|ELAB-\d+:|UID-\d+:|LINK-\d+:)", l.strip())]
# I-203：DC 判出的组合环计数（判据要求 0/0）。必须用带括号的精确串，
# 否则 `Information: ... maximum of 8 cores. (OPT-1500)` 会被算成 OPT-150。
loops150 = len(re.findall(r"\(OPT-150\)", txt))
loops314 = len(re.findall(r"\(OPT-314\)", txt))
# 实际生效的核数（run.log 里 INFO-MC 行；与 -n/DC_MC 分开记录，便于核对归一代）
_mc = re.findall(r"max_cores=(\d+)", txt)
dc_mc_eff = int(_mc[-1]) if _mc else None
area = None
m = re.search(r"Total cell area:\s+([0-9.]+)", all_txt)
if m:
    area = float(m.group(1))
cells = None
m = re.search(r"Number of cells:\s+([0-9]+)", all_txt)
if m:
    cells = int(m.group(1))
# WNS 口径（2026-11-25 修）：只从**一份**权威 timing 报告取，避免把 run.log / 其它报告里
# 的局部 slack（例如未约束 I/O 或别的 path group）混进 min，造成 `dc_qor.wns=-2.83` 与
# `report_timing` 的 "MET 0.62 / 0 违规" 自相矛盾。
#   优先 report/timing.rpt（compile 后 -max_paths 20 -nworst 3），否则 report/timing_precompile.rpt；
#   并记录来源文件、clock 名与 path group，便于人工核对。
# reg->reg 最差 slack（2026-11-25）：分块综合无 I/O 边界约束，整份报告的最小 slack 常来自
# 未约束输入路径；真正对流水线有意义的是**寄存器到寄存器**的路径。这里从同一份
# report_timing 输出里按 path block 解析 Startpoint/Endpoint 类型，只在两端都是
# flip-flop/latch 的 block 里取 min，并记录起点/终点名，便于定位。
wns_r2r = None
r2r_from = None
r2r_to = None
r2r_src = None
for _f in ("report/timing.rpt", "report/timing_precompile.rpt"):
    _p = os.path.join(out, wd, _f)
    if not os.path.isfile(_p):
        continue
    _lines = open(_p, errors="replace").read().splitlines()
    _i = 0
    while _i < len(_lines):
        if _lines[_i].strip().startswith("Startpoint:"):
            _start = _lines[_i].split(":", 1)[1].strip()
            _stype = _lines[_i + 1] if _i + 1 < len(_lines) else ""
            _end = _to = _etype = ""
            _sl = None
            _j = _i + 1
            while _j < len(_lines) and _j < _i + 2000:
                _l = _lines[_j]
                if _l.strip().startswith("Endpoint:"):
                    _end = _l.split(":", 1)[1].strip()
                    _etype = _lines[_j + 1] if _j + 1 < len(_lines) else ""
                _m = re.search(r"slack \((?:VIOLATED|MET)(?::[^)]*)?\)\s+(-?[0-9.]+)", _l)
                if _m:
                    _sl = float(_m.group(1))
                    break
                if _l.strip().startswith("Startpoint:") and _j > _i + 1:
                    break
                _j += 1
            if _sl is not None and ("flip-flop" in _stype or "latch" in _stype) and \
               ("flip-flop" in _etype or "latch" in _etype):
                if wns_r2r is None or _sl < wns_r2r:
                    wns_r2r, r2r_from, r2r_to, r2r_src = _sl, _start, _end, _f
            _i = _j + 1
        else:
            _i += 1
    if wns_r2r is not None:
        break

wns = None
wns_src = None
wns_clock = None
wns_group = None
for _f in ("report/timing.rpt", "report/timing_precompile.rpt"):
    _p = os.path.join(out, wd, _f)
    if not os.path.isfile(_p):
        continue
    _t = open(_p, errors="replace").read()
    _sl = [float(x) for x in re.findall(r"slack \((?:VIOLATED|MET)(?::[^)]*)?\)\s+(-?[0-9.]+)", _t)]
    if _sl:
        wns = min(_sl)
        wns_src = _f
        _m = re.search(r"^\s*(?:Clock|clock)\s*[:=]?\s*(\S+)", _t, re.M)
        wns_clock = _m.group(1) if _m else None
        _m = re.search(r"Path Group:\s*(\S+)", _t)
        wns_group = _m.group(1) if _m else None
        break
# report_qor 的权威汇总行（比 timing.rpt 顶 20 条路径完整）：Design WNS/TNS/viol；
# Levels of Logic 取各 path group 的最大值（最深组合级数）；编译 wall/cpu 直接取 DC 自报。
tns = None
viol = None
levels = None
compile_wall_s = None
compile_cpu_s = None
_q = rd(os.path.join(d, "report", "qor.rpt"))
_m = re.search(r"Design\s+WNS:\s+(-?[0-9.]+)\s+TNS:\s+(-?[0-9.]+)\s+Number of Violating Paths:\s+([0-9]+)", _q)
if _m:
    tns = float(_m.group(2))
    viol = int(_m.group(3))
    if wns is None:
        wns = float(_m.group(1)); wns_src = "report/qor.rpt"
_lv = [float(x) for x in re.findall(r"Levels of Logic:\s+([0-9.]+)", _q)]
if _lv:
    levels = max(_lv)
_m = re.search(r"Overall Compile Wall Clock Time:\s+([0-9.]+)", _q)
if _m:
    compile_wall_s = float(_m.group(1))
_m = re.search(r"Overall Compile Time:\s+([0-9.]+)", _q)
if _m:
    compile_cpu_s = float(_m.group(1))
families = {}
for ffr in sorted(glob.glob(os.path.join(d, "report", "family_*.rpt"))):
    fname = os.path.basename(ffr)[len("family_"):-len(".rpt")]
    _t = rd(ffr)
    _a = [float(x) for x in re.findall(r"data arrival time\s+(-?[0-9.]+)\s*$", _t, re.M)]
    _s = [float(x) for x in re.findall(r"slack \((?:VIOLATED|MET)(?::[^)]*)?\)\s+(-?[0-9.]+)", _t)]
    if _a:
        families[fname] = {"arrival_ns": min(_a), "slack_ns": (min(_s) if _s else None),
                           "paths": len(_a), "report": "report/family_%s.rpt" % fname}
netlist = os.path.join(out, "netlist.v")
if stage == "blocks":
    # 块级不产顶层 netlist.v（产物在 run/<blk>/netlist/*.v）⇒ 恒判 no_netlist 会让
    # 所有块级时序数字带 valid=False（r6c/r6e 都中招）。改为逐块检查。
    _blk_nl = sorted(glob.glob(os.path.join(out, "run", "*", "netlist", "*.v")))
    has_nl = bool(_blk_nl) and all(os.path.getsize(p) > 0 for p in _blk_nl)
else:
    has_nl = os.path.isfile(netlist) and os.path.getsize(netlist) > 0
# I-395：共享盘满时 DC 仍 rc=0、netlist 也写得出，但 report/qor.rpt 写失败（CMD-015）
# ⇒ 产物无 QoR 却曾判 valid=True。这里把「无 qor 报告」与「盘满迹象」显式判无效。
_qor_rpt = os.path.join(out, wd, "report", "qor.rpt")
has_qor = os.path.isfile(_qor_rpt) and os.path.getsize(_qor_rpt) > 0
disk_err = bool(re.search(r"CMD-015|could not open output redirect file|No space left on device", all_txt))
_bad = []
_warn = []
if rc != 0:      _bad.append("rc=%s" % rc)
if errs:         _bad.append("errors=%d" % len(errs))
# @spec-why blocks 阶段本来就不写 `netlist.v`（写盘未接），拿它当 valid 条件会让**所有块级时序数**恒
# 标 valid=False（r6c/r6e/rnstruct/fpu 全中招，facts 无法引用）。块级的映射证据是
# `report/qor.rpt`（含 DW 分配记录）+ `cells>0 && area>0`；网表未发布降为 **warn**（单独字段）。
if stage == "blocks":
    if not has_nl:
        _warn.append("netlist_not_published")
    # 映射成功的正证据：有真 area/cells（未映射 GTECH 时 area≈0）
    if not (cells and cells > 0 and area and area > 0):
        _bad.append("unmapped(cells/area=0)")
else:
    if not has_nl:   _bad.append("no_netlist")
if not has_qor:  _bad.append("no_qor_report")
if disk_err:     _bad.append("disk_full(CMD-015/ENOSPC)")
# 有 qor、无 timing 不得算 valid：report_timing 被 catch 吞掉（无时钟/无路径/盘满）时
# 旧实现仍 valid=true + wns_ns=null，而下游 timing_budget_check 对 None 直接跳过
# ⇒「无时序数据」表现为「不超预算」。
if stage in ("compile", "incr", "incr_ddc", "hier", "blocks") and wns is None:
    _bad.append("no_timing")
# blocks 阶段同样是有效产物（每块 report/qor.rpt + netlist）；此前只允许
# compile/incr/hier ⇒ 所有块级 DC 恒 valid=False、失败信息不自解释。
if stage not in ("compile", "incr", "incr_ddc", "hier", "blocks"): _bad.append("stage=%s" % stage)
if (os.environ.get("SELF_PATH") and os.environ.get("SELF_SHA")
        and _sha(os.environ.get("SELF_PATH")) not in (None, os.environ.get("SELF_SHA"))):
    _bad.append("script_changed")   # 运行期脚本被改写 ⇒ 撕裂读风险，判无效
    _warn.append("dc_synth.sh changed during run: provenance 不可信")
valid = not _bad
invalid_reason = ",".join(_bad) or None
q = {
    "valid": valid,
    "warnings": _warn,
    "provenance": {
        "rtl_fp": os.environ.get("RTL_FP") or None,
        "filelist_sha256": os.environ.get("FILELIST_SHA") or None,
        "dc_rroot": os.environ.get("DC_RROOT_EXPORT") or os.environ.get("DC_RROOT") or None,
        "host": os.environ.get("DC_HOST_EFFECTIVE") or None,
        "job_id": (open(os.path.join(out, "jobs.txt")).read().split()[0]
                   if os.path.isfile(os.path.join(out, "jobs.txt")) and open(os.path.join(out, "jobs.txt")).read().split() else None),
        "agent_tag": os.environ.get("AGENT_TAG") or None,
        "defines": os.environ.get("SYN_DEFINES") or "",
        "extra_opts": os.environ.get("DC_EXTRA_OPTS") or "", "compile_strategy": "area_min" if os.environ.get("DC_AREA_OPT") == "1" else "legacy", "area_opt": os.environ.get("DC_AREA_OPT") or "0",
        "sdc_file": os.environ.get("SDC_FILE_EFFECTIVE") or None,
        "sdc_sha256": os.environ.get("SDC_SHA") or None,
        # 约束轨道：early（bu_top 自建并 exit，此后的 user.sdc/内联 BF 报告都不执行）|
        # sdc（--sdc user.sdc）| inline（只有 dc.tcl 自带约束）。两份产物比较 QoR 前先比这个。
        "constraint_track": "early" if os.environ.get("EARLY_TCL_EFFECTIVE") else (
            "sdc" if os.environ.get("SDC_FILE_EFFECTIVE") else "inline"),
        # SRAM 文件表视图：flop（wrapper+黑盒桩）| blackbox（阵列整体黑盒）。area/WNS 只有
        # 同视图才可比。
        "sram_view": os.environ.get("SRAM_VIEW") or "flop",
        "in_delay_ns": os.environ.get("IN_DELAY") or None,
        "out_delay_ns": os.environ.get("OUT_DELAY") or None,
        "io_min_ns": os.environ.get("IO_MIN") or None,
        "unc_ns": [os.environ.get("UNC_NS") or None, os.environ.get("UNC_HOLD_NS") or None],
        # min 库（hold）：非 null 才说明 set_min_library 生效；null ⇒ hold 用 max 库，不可签核。
        "min_lib": os.environ.get("DC_MIN_DB") or None,
        "effort": os.environ.get("EFFORT") or None,
        "dc_mc": os.environ.get("DC_MC") or "0",
        "dc_use_vt": os.environ.get("DC_USE_VT") or "",
        "lib_target": os.environ.get("DC_DB") or "",
        "lib_lvt": os.environ.get("DC_LVT") or "",
        "lib_ulvt": os.environ.get("DC_ULVT") or "",
        "dc_mc_effective": dc_mc_eff,
        "period_ns": os.environ.get("PERIOD") or None,
        "script_sha256_at_submit": os.environ.get("SELF_SHA") or None,
        "script_sha256_at_publish": (_sha(os.environ.get("SELF_PATH")) if os.environ.get("SELF_PATH") else None),
        "script_changed": (_sha(os.environ.get("SELF_PATH")) != os.environ.get("SELF_SHA")
                           if (os.environ.get("SELF_PATH") and os.environ.get("SELF_SHA")) else None),
    },
    "stage": stage,
    "top": top,
    "run": wd,
    "rc": rc,
    "errors": errs[:20],
    "error_count": len(errs),
    "loops_opt150": loops150,
    "loops_opt314": loops314,
    "families": families,
    "area_um2": area,
    "cells": cells,
    "wns_ns": wns,
    "tns_ns": tns,
    "viol": viol,
    "levels": levels,
    "compile_wall_s": compile_wall_s, "total_wall_s": round(time.time() - float(os.environ.get("T0") or time.time()), 1),
    "compile_cpu_s": compile_cpu_s,
    "wns_source": wns_src,
    "wns_clock": wns_clock,
    "wns_path_group": wns_group,
    "wns_reg2reg_ns": wns_r2r,
    "wns_reg2reg_from": r2r_from,
    "wns_reg2reg_to": r2r_to,
    "wns_reg2reg_source": r2r_src,
    "qor_report": has_qor,
    "svf": ("netlist/%s.svf" % top if os.path.isfile(os.path.join(d, "netlist", top + ".svf")) else None),
    "disk_error": disk_err,
    "invalid_reason": invalid_reason,
    # blocks 不发布顶层 netlist.v（多块时它只对应"第一个有 run.log 的块"）⇒ 字段置 null，
    # 逐块网表仍在 $OUT/<wd>/netlist/ 与 dc_qor.json.units 里。
    "netlist": (None if stage == "blocks"
                else ("netlist.v" if os.path.isfile(netlist) and os.path.getsize(netlist) > 0 else None)),
    "netlist_bytes": (os.path.getsize(netlist) if (stage != "blocks" and os.path.isfile(netlist)) else 0),
    "run_log": os.path.join(wd, "run.log"),
}
json.dump(q, open(os.path.join(out, "dc_qor.json"), "w"), indent=2)
print("[dc_synth] dc_qor.json: valid=%s rc=%s area=%s um^2 wns=%s ns loops(OPT-150/314)=%s/%s reason=%s" %
      (valid, rc, area, wns, loops150, loops314, invalid_reason))
PY
}
publish_qor
[ -n "${PUBLISH_FAIL:-}" ] && FAIL=1

# ---- summary ----------------------------------------------------------------
{
  echo "# dc_synth $STAGE $(date '+%F %T')"
  echo
  echo "SYN_DEFINES=${SYN_DEFINES:-<none>}; units: time=ns area=um^2 counts=count"
  for d in "$OUT"/*/; do
    [ -f "$d/run.log" ] || continue
    echo; echo "## $(basename "$d")"
    printf '  loops: (OPT-150)=%s (OPT-314)=%s\n' \
      "$(grep -cE '\(OPT-150\)' "$d/run.log" 2>/dev/null || true)" \
      "$(grep -cE '\(OPT-314\)' "$d/run.log" 2>/dev/null || true)"
    awk '/RC=|^Error|VER-[0-9]+|ELAB-|LINK-|slack|Total cell area|Number of cells|Latch|latch|loop/' "$d/run.log" | tail -30 || true
  done
} > "$OUT/summary.md"
# 发布：累积（**不加 --delete**）+ 更新 <base>.latest 软链。发布目录按 agent/时间戳隔离，
# 因此并发/多 --out 运行不会互相修剪（旧实现 --delete 到共享 logs/synth/<stage>）。
if [ -n "$LATEST" ]; then
  mkdir -p "$LATEST"
  rsync -a "$OUT/" "$LATEST/" >/dev/null 2>&1 || log "WARN: publish to $LATEST failed"
  [ -n "${LATEST_BASE:-}" ] && ln -sfn "$(basename "$LATEST")" "${LATEST_BASE}.latest" 2>/dev/null || true
fi
if [ "$FAIL" -ne 0 ]; then
  log "done: $OUT (published -> ${LATEST:-none})"
  log "stage $STAGE FAILED (see summary.md)"
  exit 4
fi
log "done: $OUT (published -> ${LATEST:-none})"
exit 0
