#!/usr/bin/env bash
# run_core_rtl.sh — core 级 ELF 仿真一键跑（Verilator）：build → 运行 → result.json/trace.log
#
# 产物（路径由 utils/wbs_log.py 解析；供 CI / SC-1-14 读取）:
#   默认 logs/rtl_core/latest/；子代理 logs/rtl_core/<scope>/<id>/（独占目录）
#   文件: result.json（退休数/周期/tohost/status/elf_sha256）、trace.log
#        （retire trace，格式见 verification/tb/core/README.md §4）、sim.log（仿真 stdout+stderr）
#
# 退出码：0 = result.json 的 .status == "pass"；1 = fail / 超时 / 构建失败；2 = 用法错误。
#
# 用法:
#   bash utils/run_core_rtl.sh --stub                      # 自检（无工具链，自动生成 ELF）
#   bash utils/run_core_rtl.sh --stub --max-cycles 100000
#   bash utils/run_core_rtl.sh --elf /tmp/coremark.elf --max-cycles 50000000 \
#        --tohost-expect 11          # CoreMark: tohost = ITERS+1
#   bash utils/run_core_rtl.sh --elf x.elf --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
#        --rtl-extra "$(find rtl -name '*.sv')"
#   bash utils/run_core_rtl.sh --iss-trace /tmp/iss_trace.log   # 顺带对拍 ISS
#   bash utils/run_core_rtl.sh --stub --iss-check               # 自动跑 ISS 并逐条对拍
#   bash utils/run_core_rtl.sh --elf x.elf --plusarg +qy_debug    # 追加仿真 plusarg
#   bash utils/run_core_rtl.sh --elf x.elf --min-retired 10000    # 退休数下限护栏
#                                                                 # （到了 tohost 但
#                                                                 #  退休数不合理 ⇒ FAIL）
#   bash utils/run_core_rtl.sh --elf x.elf --plusarg +stall_win=2000  # 死锁判定窗口
#   XINIT=1 bash utils/run_core_rtl.sh --stub        # 4 态 X 建模快检（= --xinit）
#
# 说明：`--stub` 用 verification/tb/core/openpif_core_dut.sv（最小 RV64 解释器）当 DUT；
#       真核落地后 `--dut-src` 换成端口同名的 wrapper 即可，TB/脚本不动。
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
HERE="$ROOT/verification/tb/core"

ELF=""
MAX_CYCLES=20000000
MEM_LATENCY=1
STUB=0
DUT_SRC=""
RTL_EXTRA=""
PLUSARGS=()
LOGDIR=$(python3 "$ROOT/utils/wbs_log.py" dir rtl_core --per-agent) || exit 2
BUILD="$HERE/build/core_sim"
JOBS=0
TRACE=1
FAST_X=0
XINIT=${XINIT:-0}   # 1 = 4 态 X 建模（Verilator --x-* unique），见 --xinit
THREADS=8   # 本核实测甜点（vguide §4.1：t8 ×1.63，t16 ×0.81）
NO_ASSERT=0
REBUILD=0
ECC_BYPASS=0
DUMP=""
ISS_TRACE=""
ISS_CHECK=0
TOHOST_EXPECT=""
MIN_RETIRED=""

usage() {
  sed -n '2,/^set -uo/{/^set -uo/d;p}' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --elf)        ELF=$2; shift 2 ;;
    --max-cycles) MAX_CYCLES=$2; shift 2 ;;
    --mem-latency) MEM_LATENCY=$2; shift 2 ;;
    --stub)       STUB=1; shift ;;
    --dut-src)    DUT_SRC=$2; shift 2 ;;
    --rtl-extra)  RTL_EXTRA=$2; shift 2 ;;
    --plusarg)    PLUSARGS+=("$2"); shift 2 ;;
    --no-trace)   TRACE=0; shift ;;
    --dump)       DUMP=$2; shift 2 ;;
    --iss-trace)  ISS_TRACE=$2; shift 2 ;;
    --iss-check)  ISS_CHECK=1; shift ;;
    --tohost-expect) TOHOST_EXPECT=$2; shift 2 ;;
    --min-retired) MIN_RETIRED=$2; shift 2 ;;
    --log-dir)    LOGDIR=$2; shift 2 ;;
    --fast-x)     FAST_X=1; shift ;;
    --xinit)      XINIT=1; shift ;;
    --threads)    THREADS=$2; shift 2 ;;
    --no-assert)  NO_ASSERT=1; shift ;;
    --rebuild)    REBUILD=1; shift ;;
    --ecc-bypass) ECC_BYPASS=1; shift ;;
    --build-dir)  BUILD=$2; shift 2 ;;
    --jobs)       JOBS=$2; shift 2 ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ "$FAST_X" -eq 1 ] && [ "$XINIT" -eq 1 ] && { echo "--fast-x 与 --xinit 互斥（0 初始化 vs X 建模）" >&2; exit 2; }
command -v verilator >/dev/null || { echo "verilator not found" >&2; exit 2; }
python3 -c 'import sys' || { echo "python3 not found" >&2; exit 2; }

# ---- 仿真锁：i10 性能测量独占 / 功能回归共享（2026-12-01 改读写锁）----------------
# 背景：原先任何仿真都取独占锁 ⇒ 功能回归（regress/官方用例）被别人的 i10 长时间堵住。
# 现在：
#   QY_SIM_CLASS=perf（i10 测量）：独占；要求 shared 计数为 0 才进入。
#   QY_SIM_CLASS=func（默认，功能回归）：共享；仅在独占锁不存在时进入。
#   两者互相「双检」，保证 i10 期间没有任何并行仿真污染数据。
# 2026-12-20 user directive: all simulation tasks MUST NOT block RTL iteration.
#   Global perf/shared simulation lock is OPT-IN only (QY_PERF_LOCK=1) for explicitly
#   serialized measurement; default QY_PERF_LOCK=0 lets functional TB/RTL iterations run
#   alongside any long perf/boot simulation. Build lock below is per RTL fingerprint.
QY_PERF_LOCK=${QY_PERF_LOCK:-0}
QY_SIM_CLASS=${QY_SIM_CLASS:-func}
QY_PERF_LOCK_DIR=${QY_PERF_LOCK_DIR:-/tmp/openpif_perf.lock}
QY_SIM_SHARED_DIR=${QY_SIM_SHARED_DIR:-/tmp/openpif_sim.shared}
PERF_LOCK_HELD=0
SHARED_LOCK_HELD=0
_shared_release(){ [ "$SHARED_LOCK_HELD" = 1 ] && { mv "$QY_SIM_SHARED_DIR/$$" "$QY_SIM_SHARED_DIR/.done.$$" 2>/dev/null || true; SHARED_LOCK_HELD=0; }; }
_perf_lock_release() {
  _shared_release
  # 心跳随属主退出（否则孤儿心跳会让 mtime 永远新鲜 ⇒ 幽灵锁永不被回收）
  if [ -n "${_PERF_HB:-}" ]; then kill "$_PERF_HB" 2>/dev/null || true; _PERF_HB=; fi
  if [ "$PERF_LOCK_HELD" = 1 ]; then
    _rl_pid=$(sed -n 2p "$QY_PERF_LOCK_DIR/info" 2>/dev/null || echo '')
    if [ "$_rl_pid" = "$$" ]; then
      mv "$QY_PERF_LOCK_DIR" "${QY_PERF_LOCK_DIR}.released.$$" 2>/dev/null || true
    else
      echo "[run_core_rtl] perf 锁已不属本进程（info pid=${_rl_pid:-空}），跳过释放" >&2
    fi
    PERF_LOCK_HELD=0
  fi
}
# TERM/INT：bash 的 trap 处理完会继续执行脚本 ⇒ 必须显式 exit
trap _perf_lock_release EXIT
trap '_perf_lock_release; exit 143' TERM
trap '_perf_lock_release; exit 130' INT
# 2026-12-01：死 pid 标记会把 perf 锁永久堵死（进程已死但标记还在，计数每 10 s 重算不会自愈）。
# 只在 pid 仍存活时计入。非数字文件名（异常残留）按"存在即计入"保守处理。
_shared_count(){
  local n=0 f b
  for f in "$QY_SIM_SHARED_DIR"/*; do
    [ -f "$f" ] || continue
    b=$(basename "$f")
    case "$b" in .done.*) continue ;; esac
    case "$b" in ''|*[!0-9]*) n=$((n+1)); continue ;; esac
    [ -d "/proc/$b" ] && n=$((n+1))
  done
  echo "$n"
}
if [ "$QY_PERF_LOCK" = 1 ]; then
  if [ "$QY_SIM_CLASS" = "perf" ]; then
    _i=0
    while :; do
      _sc=$(_shared_count)
      if [ "${_sc:-0}" -gt 0 ]; then
        [ $(( _i % 12 )) -eq 0 ] && echo "[run_core_rtl] 等待：${_sc} 个功能回归在跑（perf 需独占）"
        _i=$((_i+1)); sleep 10; continue
      fi
      if mkdir "$QY_PERF_LOCK_DIR" 2>/dev/null; then
        # 锁主归属（2026-12-02 定案）：默认取 QY_PERF_LOCK_OWNER → AGENT_TAG → whoami，
        # 再加一行 intent（QY_PERF_INTENT）。目的：**不带任何参数也有归属**——今天
        # `XtHeadMarch` 因 info 里只有 `run_core_rtl(perf)` 等了 35 min 才确认锁主。
        _pl_agent=${QY_PERF_LOCK_OWNER:-${AGENT_TAG:-$(whoami)}}
        _pl_intent=${QY_PERF_INTENT:-unspecified}
        printf '%s\n%s\n%s\nagent=%s\nintent=%s\n' \
          "${_pl_agent}(perf)" "$$" "$(date -Iseconds)" "$_pl_agent" "$_pl_intent" \
          > "$QY_PERF_LOCK_DIR/info"
        PERF_LOCK_HELD=1
        if [ "$(_shared_count)" -gt 0 ]; then   # 竞态：拿锁瞬间又有 func 进来 ⇒ 让出
          mv "$QY_PERF_LOCK_DIR" "${QY_PERF_LOCK_DIR}.race.$$" 2>/dev/null || true; PERF_LOCK_HELD=0; sleep 5; continue
        fi
        # 心跳只在自己属主活着时续命：属主被 SIGKILL 后心跳立即退出 ⇒ mtime 冻结 ⇒ 回收条件才能成立。
        # `$$` 在 bash 的 `( … ) &` 子 shell 里**不变**，且与属主同 namespace ⇒ `kill -0` 可信。
        # `sleep 60 & wait` 让 trap 里的 kill 立刻生效（不必等 sleep 醒来）。
        ( while kill -0 $$ 2>/dev/null; do sleep 60 & wait $!; touch "$QY_PERF_LOCK_DIR/info" 2>/dev/null || exit 0; done ) & _PERF_HB=$!
        echo "[run_core_rtl] perf 独占锁已取得（$QY_PERF_LOCK_DIR）"
        break
      fi
      _owner=$(sed -n 1p "$QY_PERF_LOCK_DIR/info" 2>/dev/null || echo '?')
      _pid=$(sed -n 2p "$QY_PERF_LOCK_DIR/info" 2>/dev/null || echo '')
      _age=$(( ( $(date +%s) - $(stat -c %Y "$QY_PERF_LOCK_DIR/info" 2>/dev/null || date +%s) ) / 60 ))
      # 2026-12-01：幽灵持有（进程已死但心跳子进程仍在 touch info）⇒ 心跳永不超时。
      # 判据（Main 2026-12-02 裁定）：① 心跳 age>=180 s 为主判据（活属主必然 touch）
      #   ② 本 namespace 看不到 verilator_bin / make|verilator / core_sim（兜底）
      #   ③ info pid 不在 /proc —— **仅辅助**（跨 pid namespace 下恒不成立，不单独判死）
      # 心跳已改为「属主死即自退」⇒ ① 在僵尸场景下必然成立，不会像旧版那样永假。
      _silent=$(( $(date +%s) - $(stat -c %Y "$QY_PERF_LOCK_DIR/info" 2>/dev/null || date +%s) ))
      _alive_pid=0; [ -n "$_pid" ] && [ -d "/proc/$_pid" ] && _alive_pid=1
      # 注意：`pgrep -c` 无匹配时**打印 0 但退出码为 1**，故只能用 `|| true` 兜住，
      # 不能 `|| echo 0`（会得到 "0\n0" ⇒ `-eq` 报错 ⇒ 判据恒假，幽灵锁永不回收）。
      _nv=$(pgrep -c verilator_bin 2>/dev/null || true)
      _nm=$(pgrep -cf '(^|/)make |verilator ' 2>/dev/null || true)
      _ncs=$(pgrep -c core_sim 2>/dev/null || true)
      if [ "$_silent" -ge 180 ] && [ "${_nv:-0}" -eq 0 ] && [ "${_nm:-0}" -eq 0 ] && [ "${_ncs:-0}" -eq 0 ]; then
        echo "[run_core_rtl] perf 锁判幽灵（silent=${_silent}s owner=$_owner pid=$_pid pid_in_proc=$_alive_pid，无 verilator/make/core_sim）⇒ 回收"
        mv "$QY_PERF_LOCK_DIR" "${QY_PERF_LOCK_DIR}.stale.$$" 2>/dev/null || true; continue
      fi
      [ $(( _i % 12 )) -eq 0 ] && echo "[run_core_rtl] 等待 perf 独占锁（owner=$_owner pid=$_pid 已 ${_age}m）"
      _i=$((_i+1)); sleep 10
    done
  else
    _i=0
    while :; do
      if [ -d "$QY_PERF_LOCK_DIR" ]; then
        # 2026-12-01：独占锁可能被「心跳在刷但没在仿真」的持有者占着（构建/收口阶段或幽灵），
        # 此时功能回归被无谓阻塞。规则：独占存在但连续两次采样都看不到 verilator_bin ⇒ 放行（告警）。
        _nv1=$(pgrep -c verilator_bin 2>/dev/null || echo 0)
        if [ "${_nv1:-0}" = "0" ]; then
          sleep 5
          _nv2=$(pgrep -c verilator_bin 2>/dev/null || echo 0)
          if [ "${_nv2:-0}" = "0" ]; then
            _owner=$(sed -n 1p "$QY_PERF_LOCK_DIR/info" 2>/dev/null || echo '?')
            echo "[run_core_rtl] WARN: perf 独占锁存在（owner=$_owner）但 10s 内无 verilator ⇒ 功能回归放行（共享）"
          else
            [ $(( _i % 12 )) -eq 0 ] && echo "[run_core_rtl] 等待：perf 独占锁正在仿真"
            _i=$((_i+1)); sleep 10; continue
          fi
        else
          [ $(( _i % 12 )) -eq 0 ] && echo "[run_core_rtl] 等待：perf 独占锁被占（owner=$(sed -n 1p "$QY_PERF_LOCK_DIR/info" 2>/dev/null || echo '?')）"
          _i=$((_i+1)); sleep 10; continue
        fi
      fi
      mkdir -p "$QY_SIM_SHARED_DIR" || break
      : > "$QY_SIM_SHARED_DIR/$$"
      SHARED_LOCK_HELD=1
      # 二次检查（2026-12-01 恢复）：进共享后再看一次独占 —— 若此刻已在真仿真（verilator>0）
      # 立刻让出，避免与 perf 拉起的 i10 同拍污染；只有「独占存在但无 verilator」才允许滞留。
      if [ -d "$QY_PERF_LOCK_DIR" ]; then
        _nv3=$(pgrep -c verilator_bin 2>/dev/null || echo 0)
        if [ "${_nv3:-0}" -gt 0 ]; then
          echo "[run_core_rtl] perf 已开始仿真（verilator=${_nv3}）⇒ 让出共享锁并重试"
          _shared_release; sleep 3; continue
        fi
      fi
      echo "[run_core_rtl] 功能回归共享锁（$QY_SIM_SHARED_DIR/$$）"
      break
    done
  fi
fi
mkdir -p "$LOGDIR" "$BUILD"

# ---- DUT 选择 -------------------------------------------------------------
DUT_NAME="stub"
if [ -z "$DUT_SRC" ]; then
  if [ -f "$ROOT/rtl/core/openpif_core_top.sv" ]; then
    echo "[run_core_rtl] 注意: rtl/core/openpif_core_top.sv 已存在，但 harness 需要端口适配 wrapper；" >&2
    echo "              请用 --dut-src <wrapper.sv>（模块名必须是 openpif_core_dut）。" >&2
    echo "              本次仍按 --stub 跑（若未加 --stub 也按桩处理）。" >&2
  fi
  DUT_SRC="$HERE/openpif_core_dut.sv"
elif [ "$STUB" -eq 1 ]; then
  DUT_SRC="$HERE/openpif_core_dut.sv"
else
  DUT_NAME=$(basename "$DUT_SRC" .sv)
fi
if [ ! -f "$DUT_SRC" ]; then
  echo "DUT 源文件不存在: $DUT_SRC" >&2
  exit 2
fi

# ---- ELF：缺省用自检程序（仅桩）-------------------------------------------
if [ -z "$ELF" ]; then
  if [ "$STUB" -eq 1 ] || [ "$DUT_SRC" = "$HERE/openpif_core_dut.sv" ]; then
    ELF="$BUILD/selftest/selftest.elf"
    mkdir -p "$(dirname "$ELF")"
    if ! python3 "$HERE/selftest/gen_selftest.py" --out "$ELF"; then
      echo "自检 ELF 生成失败" >&2
      exit 2
    fi
    echo "[run_core_rtl] 未指定 --elf，使用自检程序: $ELF"
  else
    echo "必须指定 --elf（或用 --stub 跑自检）" >&2
    exit 2
  fi
fi
if [ ! -f "$ELF" ]; then
  echo "ELF 不存在: $ELF" >&2
  exit 2
fi

# ---- 构建 -----------------------------------------------------------------
OBJ="$BUILD/obj"
SRCS=(
  "$HERE/tb_openpif_core.sv"
  "$HERE/openpif_core_axi_ram.sv"
  "$HERE/gold_taint_track.sv"      # gold 地址级 taint 集合（+gold/+sgold 用）
  "$DUT_SRC"
  "$HERE/core_sim_driver.cpp"
)
# 取指流不变量检查器只在真核 wrapper 里实例化（stub 构建没有 rtl/ 里的包）
case "$DUT_SRC" in
  *core_dut_rtl.sv) SRCS+=("$HERE/fe_stream_check.sv") ;;
esac
# shellcheck disable=SC2206
if [ -n "$RTL_EXTRA" ]; then
  SRCS+=($RTL_EXTRA)
fi

VOPTS=(--binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME
       --top-module tb_openpif_core)
# 模型 C++ 优化级：Verilator 对生成模型默认 OPT_FAST/OPT_GLOBAL = -Os；`-CFLAGS` 落在
# 编译命令末尾 ⇒ 覆盖 -Os（构建日志可验 `g++ -Os … -O3`）。官方 TB 上实测 ×1.47
# （reports/verification/verilator_speed.md §4.2）；同一模型生成器同样受益。
# 空串 = 回到 Verilator 默认 -Os。
[ -n "${QY_CXX_OPT:--O3}" ] && VOPTS+=(-CFLAGS "${QY_CXX_OPT:--O3}")
# 真核 wrapper 才有 u_core 层级；stub 构建不定义该宏，避免层次引用编译失败
case "$DUT_SRC" in
  *core_dut_rtl.sv) VOPTS+=(-DQY_REAL_DUT) ;;
esac
if [ "$THREADS" -gt 1 ]; then
  VOPTS+=("--threads" "$THREADS")
  # vguide §3.3：t8 之上 mtasks 500 再 +1.0%（2000 会掉到 ×0.72）
  VOPTS+=("--threads-max-mtasks" "${QY_MAX_MTASKS:-500}")
fi
# 构建时间（不影响运行吞吐）：切块降低编译内存/并行度
VOPTS+=(--output-split-cfuncs 10000)
# 存档/续跑（用户 2026-12-08 指令）：--savable。
# 工具限制（Verilator 5.054 实测）：`--timing` 与 `--savable` 不能同时用
#   %Error: Unsupported: --timing and --savable not supported together
# 本 core TB 以 SV `#` 延迟建时钟 ⇒ 默认构建带 --timing。
# 因此：默认 **不开**；若确实需要存档，用 C++ 时钟改造的 TB（参考 boot 的 --cc --no-timing）
# 或显式 `QY_SAVABLE=1 QY_NO_TIMING=1`（需 TB 不依赖 SV 延迟）。
if [ "${QY_SAVABLE:-0}" = "1" ]; then
  if [ "${QY_NO_TIMING:-0}" = "1" ]; then
    _nv=(); for _a in "${VOPTS[@]}"; do [ "$_a" = "--timing" ] || _nv+=("$_a"); done
    VOPTS=("${_nv[@]}")
    VOPTS+=(--no-timing --savable)
  else
    echo "[run_core_rtl] ERROR: QY_SAVABLE=1 需要 QY_NO_TIMING=1（Verilator 5.054: --timing 与 --savable 互斥）" >&2
    exit 2
  fi
fi
if [ "$ECC_BYPASS" -eq 1 ]; then
  echo "[run_core_rtl] WARNING: ECC BYPASS ACTIVE (SIM-only; not for signoff/CRC evidence)" >&2
  VOPTS+=(-DQY_ECC_BYPASS)
fi
if [ "$NO_ASSERT" -eq 1 ]; then VOPTS+=(--no-assert); fi
if [ "$FAST_X" -eq 1 ]; then
  # 性能/跑分模式：不做 X 传播建模（不要用于复位/未初始化检查）
  VOPTS+=(--x-assign fast --x-initial 0)
fi
if [ "$XINIT" -eq 1 ]; then
  # 4 态近似：未初始化 flop/阵列取"每信号唯一随机值"（VCS 里是 X）。
  # 这是 I-120 的快检口径：RTL 只要把未初始化值当有效数据用，这里就会改行为。
  # 注意 Verilator 无真 4 态，随机值随构建变化 ⇒ 这是"发现问题"的快速回归，
  # 不是判据（判据仍是 VCS 4 态官方 TB）。
  VOPTS+=(--x-assign unique --x-initial unique --x-initial-edge)
fi
if [ "$JOBS" -gt 0 ]; then VOPTS+=(-j "$JOBS"); else VOPTS+=(-j 0); fi
# A/B 用 RTL 定义注入（本机 worktree 证据跑用；不影响默认构建）：
#   QY_RTL_DEFINES="-DIBUF_BYPASS=1 -DFTQ_FLOW_REG=1" bash utils/run_core_rtl.sh ...
if [ -n "${QY_RTL_DEFINES:-}" ]; then
  read -r -a _qydefs <<< "$QY_RTL_DEFINES"
  VOPTS+=("${_qydefs[@]}")
  echo "[run_core_rtl] RTL defines: $QY_RTL_DEFINES" >&2
fi

# 构建指纹：源文件 (path,sha256) + 生成选项（不含 -Mdir，避免自指）。
# @spec-why 曾用 (path,size,mtime)：`cp -p` / `tar -x` 会保留 mtime，若换入的文件
#   大小恰好相同（例如只搬声明位置、只改注释），指纹不变 ⇒ 复用旧 core_sim，
#   拍数来自另一棵树（I-410/I-411 的 ±40k 混淆项排查即踩此风险）。改为内容哈希后，
#   任何内容改动都会触发重建。
# `include 切片（*.svh）也是 RTL 源：只改切片时父 .sv 的哈希不变，必须一并进指纹（I-410 同类）。
SLICES=$(find "$ROOT/rtl" -name '*.svh' 2>/dev/null | sort | tr '\n' ' ')
FP=$( { for f in "${SRCS[@]}" $SLICES; do printf '%s ' "$f"; sha256sum "$f" | cut -d' ' -f1; done; printf '%s\n' "${VOPTS[@]}"; } | md5sum | cut -d' ' -f1 )
# 每个指纹独立 obj 目录：并行 A/B 不会互相 rm 或复用半成品
OBJ="$BUILD/obj-$FP"
FPFILE="$OBJ/.build_fp"
VOPTS+=(-Mdir "$OBJ" -o core_sim)
# 构建锁：只串行化同一 RTL 指纹的 OBJ，避免不同指纹的 RTL 迭代互相阻塞
# （旧实现锁整个 $BUILD，长构建会挡住新指纹迭代）。
exec 9>"$BUILD/.lock.$FP"
flock 9
if [ "${REBUILD:-0}" -eq 0 ] && [ -x "$OBJ/core_sim" ] && [ -f "$FPFILE" ] && [ "$(< "$FPFILE")" = "$FP" ]; then
  echo "[run_core_rtl] 复用构建 (fp=$FP)"
else
  echo "[run_core_rtl] 构建: DUT=$(basename "$DUT_SRC") fp=$FP"
  [ "${REBUILD:-0}" -ne 0 ] && { [ -d "$OBJ" ] && mv "$OBJ" "$OBJ.bak.$(date +%s)"; }
  if ! verilator "${VOPTS[@]}" "${SRCS[@]}" > "$BUILD/build.log" 2>&1; then
    echo "BUILD FAIL（详见 $BUILD/build.log）" >&2
    tail -40 "$BUILD/build.log" >&2
    exit 1
  fi
  echo "$FP" > "$FPFILE"
fi
flock -u 9
exec 9>&-

# ---- 运行 -----------------------------------------------------------------
SIMARGS=("+elf=$ELF" "+max_cycles=$MAX_CYCLES" "+mem_latency=$MEM_LATENCY"
         "+result=$LOGDIR/result.json" "+dut=$DUT_NAME")
if [ "$TRACE" -eq 1 ]; then
  SIMARGS+=("+trace=$LOGDIR/trace.log")
fi
if [ -n "$DUMP" ]; then
  SIMARGS+=("+dump=$DUMP")
fi
if [ -n "$TOHOST_EXPECT" ]; then
  SIMARGS+=("+tohost_expect=$TOHOST_EXPECT")
fi
if [ -n "$MIN_RETIRED" ]; then
  SIMARGS+=("+min_retired=$MIN_RETIRED")
fi
if [ ${#PLUSARGS[@]} -gt 0 ]; then
  SIMARGS+=("${PLUSARGS[@]}")
fi

# 先清掉上一次的产物，避免初始化失败时读到陈旧的 result.json / trace.log
mkdir -p temp/deleted
mv -f "$LOGDIR/result.json" temp/deleted/ 2>/dev/null || true
mv -f "$LOGDIR/trace.log" temp/deleted/ 2>/dev/null || true

echo "[run_core_rtl] 运行: ${SIMARGS[*]}"
sim_rc=0
"$OBJ/core_sim" "${SIMARGS[@]}" > "$LOGDIR/sim.log" 2>&1 || sim_rc=$?

if [ ! -f "$LOGDIR/result.json" ]; then
  echo "RUN FAIL: 未生成 result.json（sim_rc=$sim_rc，详见 $LOGDIR/sim.log）" >&2
  tail -40 "$LOGDIR/sim.log" >&2
  exit 1
fi

# ---- 结果判读 -------------------------------------------------------------
read -r status retired cycles tohost lines < <(python3 - "$LOGDIR/result.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
print(r.get("status"), r.get("retired"), r.get("cycles"),
      r.get("tohost_hex"), r.get("retire_events"))
PY
)

trace_lines=0
if [ -f "$LOGDIR/trace.log" ]; then
  trace_lines=$(wc -l < "$LOGDIR/trace.log")
fi

echo "[run_core_rtl] status=$status retired=$retired cycles=$cycles tohost=$tohost trace_lines=$trace_lines(sim=$lines)"
if [ "$TRACE" -eq 1 ] && [ "$trace_lines" != "$lines" ]; then
  echo "[run_core_rtl] WARN: trace 行数($trace_lines) != result.retire_events($lines)" >&2
fi

# ---- 可选：自动跑 ISS 生成轨迹（--iss-check）------------------------------
if [ "$ISS_CHECK" -eq 1 ] && [ -z "$ISS_TRACE" ]; then
  if command -v go >/dev/null && [ -d "$ROOT/models/model_v2/cmd/iss" ]; then
    ISS_TRACE="$LOGDIR/iss_trace.log"
    echo "[run_core_rtl] 跑 ISS 生成对拍轨迹: $ISS_TRACE"
    # ELF 路径转绝对：下方切换工作目录到 models/model_v2/ 后相对路径会失效
    ELF_ABS=$(realpath "$ELF")
    if ! ( cd "$ROOT/models/model_v2" && go run ./cmd/iss --elf "$ELF_ABS" --max-inst 2000000 \
             --trace-pc=0-ffffffffffff ) > "$LOGDIR/iss.json" 2> "$ISS_TRACE"; then
      echo "[run_core_rtl] WARN: ISS 运行失败，跳过对拍" >&2
      ISS_TRACE=""
    fi
  else
    echo "[run_core_rtl] WARN: 没有 go 或 models/model_v2/cmd/iss，跳过 --iss-check" >&2
  fi
fi

# ---- 可选：与 ISS 轨迹对拍 ------------------------------------------------
diff_rc=0
if [ -n "$ISS_TRACE" ]; then
  if [ -f "$ISS_TRACE" ] && [ -f "$LOGDIR/trace.log" ]; then
    if ! python3 "$HERE/trace_diff.py" --rtl "$LOGDIR/trace.log" --iss "$ISS_TRACE"; then
      diff_rc=1
    fi
  else
    echo "[run_core_rtl] WARN: --iss-trace 文件或 trace.log 缺失，跳过对拍" >&2
  fi
fi

if [ "$status" = "pass" ] && [ "$sim_rc" -eq 0 ] && [ "$diff_rc" -eq 0 ]; then
  echo "[run_core_rtl] PASS -> $LOGDIR/result.json"
  exit 0
fi

echo "[run_core_rtl] FAIL status=$status sim_rc=$sim_rc diff_rc=$diff_rc（详见 $LOGDIR/sim.log）" >&2
tail -20 "$LOGDIR/sim.log" >&2
exit 1
