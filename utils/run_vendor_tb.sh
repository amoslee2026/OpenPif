#!/usr/bin/env bash
# run_vendor_tb.sh — 厂商 SMART 官方用例（vendor_tb）在 OPENPIF 上的一键回归
#
# !! 定位（2026-12-08 ，台账 I-OFFICIAL19-GATE-OFF）：**参考基线，不是判据/门**。
#    vendor_tb 全量例已退出 sanity_merge/main_advance/goal.tsv 的判据；等价域覆盖由
#    ACT（act-elfs-v3）+ ext 14 + verification/testcases/directed（run_all.sh 7 例）+
#    legacy 承担，矩阵见 reports/experiment/coverage-extend-20261208.md。
#    本脚本保留下来供人工对照"厂商用例视角"的结论；它的 PASS 不再作为合并门。
#
# 做什么
#   1) 用 厂商 A 工具链 + 厂商 tests/lib/Makefile 编译 19 个用例（verification/tb/vendor/build_case.sh）；
#   2) 默认提交到 远端节点 用 VCS 跑（一次编译 simv，全量例并行，各自独立目录）；
#      `--local` 用本机 Verilator 跑同一套 TB（快速迭代/无集群时）；
#   3) 结果写 logs/vendor_tb/latest/summary.md，含精确的
#      `PASS=<n> FAIL=<n> BLOCKED=<n> n/a=<n>` 行（SC-1-03 的 check_cmd grep 这两项）
#      与逐用例表（状态/周期/证据路径）。
#
# 判据（与厂商 logical/tb/tb.v 一致，见 verification/tb/vendor/tb_vendor_core.sv 头注释）
#   PASS  = crt0 __exit magic 0x444333222 退休 / NC 别名窗口写入低 32 bit magic
#   FAIL  = crt0 __fail magic 0x2382348720 / 超时 / 无退休窗口 / 同一指令自环
#           （`debug` 例是 `c.j LOOP` 自环，`+dbg_case` 时这两条判据让位给调试序列自检）
#   BLOCKED = 编译或仿真环境问题（工具链/集群/编译错误），非用例结论
#   n/a   = 依赖 OPENPIF 不具备的旧设计特性，见 CASES_NA（**目前为空**：
#           `debug` 例在 phase 2 步骤 2 已由 TB 自写的 JTAG→DTM→DMI→DM 序列判 PASS）
#
# 用法
#   bash utils/run_vendor_tb.sh                     # 远端节点 VCS，全 全量例
#   bash utils/run_vendor_tb.sh --local             # 本机 Verilator
#   bash utils/run_vendor_tb.sh --cases hello_world,csr --local
#   bash utils/run_vendor_tb.sh --jobs 8 --max-cycles 5000000
#   bash utils/run_vendor_tb.sh --crt0=vendor --cases hello_world   # 厂商 crt0 留证
#   bash utils/run_vendor_tb.sh --no-submit         # 只生成远端脚本/文件表
#   bash utils/run_vendor_tb.sh --probes [--local]  # 台账探针（I-99/I-100/I-101），rc=0 = 全绿
#                                                     # 判据 verification/tb/vendor/cases/PROBES.md
#   XINIT=1 bash utils/run_vendor_tb.sh --local --cases hello_world
#                                                     # I-120 快检：4 态 X 近似构建
#                                                     # （--x-assign/--x-initial unique，
#                                                     # 未初始化 flop 取随机值）。构建落
#                                                     # build/vsim_x，结果照常落 logs/。
#                                                     # 随机值随构建变化 ⇒ 发现问题用，
#                                                     # 判据仍是 VCS 4 态。
#
# VCS view（仅在推送副本上做）：远端作业在编译前把 `rtl/mem/*.sv` 的 `always_ff`
# 降级为 `always`（存储模型的 `initial` 预置与 always_ff 同驱动数组会被 VCS 判
# Error-[ICPD]）。**仓库 RTL 不改**，只作用于 rsync 到 远端节点 的工作副本；等价于
# utils/synth/dc_view.py 的"生成一份工具专用视图"思路。
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
. utils/paths.sh 2>/dev/null || true
# Verilator 二进制构建的唯一真源（--local 通道与 run_directed_case.sh 共用）
. utils/vendor_sim_build.sh

HOST=${OFFICIAL_HOST:-${EDA_NODE:-远端节点}}
QUEUE=${QUEUE:-rhel8}
NJOBS=8
MEM=${MEM:-8000}
MAX_CYCLES=${MAX_CYCLES:-0x3000000}
LOCAL=0
SUBMIT=1
SHADOW=0        # 1 = 保留 RTL 影子表/一致性断言（严格）；0 = +no_shadow_prf
PROBES=0        # 1 = 只跑台账探针（--probes），按 PROBE_EXPECT 判绿
SELF_TEST=0     # 1 = 只跑 --self-test（解析/自检逻辑，喂合成 sim.log）
XINIT=${XINIT:-0}  # 1 = 本机 Verilator 用 4 态 X 近似（--x-assign/--x-initial unique）构建
# 模型 C++ 优化级：Verilator 对生成模型默认 OPT_FAST/OPT_GLOBAL = -Os。`-CFLAGS` 落在
# 编译命令末尾 ⇒ 覆盖 -Os。本机实测 coremark 100 k 窗口 5 209 → 7 681 拍/s（×1.47），
# 构建 88 → 94 s；全 全量例 PASS 且逐例 cycles 不变。空串 = 回到 Verilator 默认 -Os。
# 证据：reports/verification/verilator_speed.md §4.2 / §6.3。
VX_CFLAGS=${VX_CFLAGS:--O3}
CASES=""
EXTRA_PLUS=""
CRTC0=hp
TS=$(date +%Y%m%dT%H%M%SZ)
OUT_SET=${OUT:+1}
BUILDDIR=${OFFICIAL_BUILD:-logs/vendor_tb/build}
# 绝对路径的 OFFICIAL_BUILD 允许（本机私有构建目录）；拼绝对路径时不再重复加 $ROOT
case "$BUILDDIR" in /*) BABS=$BUILDDIR ;; *) BABS=$ROOT/$BUILDDIR ;; esac

# ---- 构建目录独占（I-512，2026-11-29）-------------------------------------
# `logs/vendor_tb/build/` 是**跨 run 共享**的用例构建目录（缓存 Verilator 二进制与每例 ELF）。
# 两个 run 并发时会互相重编 ELF ⇒ 出现 `FAIL@50386` 这类**假数**（2026-11-29 实测：
# 17 例统一 FAIL，hp crt0 同例单独跑 PASS）。只读 AF 不能省缓存（Verilator 重建 ~5–8 min），
# 所以用 mkdir 锁串行化：拿不到锁且显式关了等待（OFFICIAL_BUILD_WAIT=0）才退回私有目录。
_lk=""   # 只在未给 OFFICIAL_BUILD 时被赋值；下面的 prune 循环要用它，set -u 下必须先初始化
if [ -z "${OFFICIAL_BUILD:-}" ]; then
  _lk="$BABS/.lock"
  mkdir -p "$BABS"
  _waited=0; _wait_max=${OFFICIAL_BUILD_WAIT:-900}
  until mkdir "$_lk" 2>/dev/null; do
    _age=$(( ( $(date +%s) - $(stat -c %Y "$_lk" 2>/dev/null || echo 0) ) ))
    if [ "$_age" -gt 1800 ]; then mv "$_lk" "$_lk.stale.$(date +%s)" 2>/dev/null; continue; fi
    if [ "$_waited" -ge "$_wait_max" ]; then
      BABS="$BABS-$TS"; mkdir -p "$BABS"
      echo "[official] WARN: 共享构建目录被占用 ${_waited}s ⇒ 本轮改用私有 $BABS（不会污染别人的 ELF）" >&2
      break
    fi
    printf '[official] 等共享构建目录锁… %ss\n' "$_waited" >&2
    sleep 15; _waited=$(( _waited + 15 ))
  done
  if [ -d "$_lk" ]; then
    printf '%s\n%s\n' "${BASHPID:-$$}" "$(date -Iseconds)" > "$_lk/info" 2>/dev/null
    trap 'mv "$_lk" "$_lk.done.$(date +%s)" 2>/dev/null || true' EXIT
  fi
fi

# 回落私有目录会累积（每次争用生成 build-<TS>，内含数十 MB 的 vsim* obj）。
# 按仓库"删除 = mv 到 temp/deleted"的规矩，回收 2 天以上的私有构建目录（I-512）。
_prune_root="$(dirname "$BABS")"
mkdir -p "$ROOT/temp/deleted" 2>/dev/null || true
for _d in "$_prune_root"/build-*; do
  [ -d "$_d" ] || continue
  [ "${_d##*/}" = "$_lk" ] && continue
  if [ "$(find "$_d" -maxdepth 0 -mtime +2 2>/dev/null | wc -l)" -ge 1 ]; then
    mv "$_d" "$ROOT/temp/deleted/$(basename "$_d").$(date +%s)" 2>/dev/null || true
    echo "[official] 回收陈旧私有构建目录 ${_d}" >&2
  fi
done

CASE_ORDER=(max_power_novec dynamic_freq ISA_AMO smoke_bus debug ISA_THEAD
            max_power_multicore_novec cache_op ISA_FP ISA_IMAC coremark
            didt_wfi_novec hello_world MMU csr ISA_BARRIER plic_int
            didt_nop_novec sleep)
# 台账探针（--probes）：源码 verification/tb/vendor/cases/，判据 = print.log 逐字节等于期望流 + RESULT=PASS
PROBE_ORDER=(i99_csr_ext i106_csr_dbg i100_unalign i101_rev i101_cmo)
declare -A PROBE_EXPECT=(
  [i99_csr_ext]="ABCD"
  [i106_csr_dbg]="ABCDEFGH"
  [i100_unalign]="111111"      # 固定：MM=0 必须 trap（spec/ip/csr.md:157，I-128），不放宽
  [i101_rev]="VW"
  [i101_cmo]="M"
)

# 每例附加 plusarg（唯一来源；本机与 VCS 通道都读生成的 args/<case>.txt）
#   sleep：厂商 sleep_test.c 用 **APB timer1 → PLIC 源 18**（`*(PLIC_CORE0_INT_PRIO+18)`,
#          `|= 1UL<<18`，reload 8000）。timer 由 vendor_axi_ram 的 APB timer 模型真驱动
#          PLIC 源 18（不再外部注入 `+plic_src`）；只保留 `+require_claim=1` 验"中断真被处理"。
#   plic_int：厂商用例把 ID 16 的优先级/enable 打开后 wfi ⇒ 200 拍注入源 16。
declare -A CASE_ARGS=(
  [plic_int]="+plic_src=16 +plic_delay=200 +require_claim=1"
  [sleep]="+require_claim=1"   # timer1 由 vendor_axi_ram 的 APB timer 模型驱动 PLIC 源 18
  # debug：程序是 `c.j LOOP` 自环，PASS 由 TB 的 JTAG→DTM→DMI→DM 自检给出
  #   （+dbg_case 关掉 stuck/idle 判据并启用调试序列；+dbg_pb_mem 开 0x1F00_5000 页）
  [debug]="+dbg_case=1 +dbg_pb_mem=1"
)

# 依赖旧设计特性、OPENPIF 不具备的用例（n/a）：<case>|<一行理由>
# 目前为空：`debug` 已在 phase 2 步骤 2 接入调试壳（jtAG/DTM/DMI/DM→hart 全链路），
# 见 spec/design/mas_debug.md §7.5「步骤 2」与 verification/tb/vendor/tb_vendor_core.sv 的
# 「调试序列」段。
declare -A CASES_NA=()

# 解析自检（I-233）用的解析函数：聚合与 --self-test 共用同一条代码路径
parse_result_line() { # $1 = case 名, $2 = sim.log 路径 -> 打印 "RESULT <case> <STATUS> <cycles>" 或空
  local c=$1 simlog=$2
  timeout 10 grep -oE "RESULT $c (PASS|FAIL|BLOCKED) [0-9]+" "$simlog" 2>/dev/null | tail -1 || true
}

self_test_parse() { # 喂合成日志，验证解析与“全 BLOCKED 且零 RESULT”自检逻辑
  local d rc=0 got
  d=$(mktemp -d) || return 2
  printf 'noise\nRESULT caseA PASS 12345\nmore\n' > "$d/caseA.sim.log"
  : > "$d/caseB.sim.log"
  printf 'RESULT caseC BLOCKED 0\n' > "$d/caseC.sim.log"

  got=$(parse_result_line caseA "$d/caseA.sim.log")
  [ "$got" = "RESULT caseA PASS 12345" ] || { echo "SELF-TEST FAIL: pass 解析 ($got)" >&2; rc=1; }
  got=$(parse_result_line caseB "$d/caseB.sim.log")
  [ -z "$got" ] || { echo "SELF-TEST FAIL: 空日志应解析为空 ($got)" >&2; rc=1; }
  got=$(parse_result_line caseC "$d/caseC.sim.log")
  [ "$got" = "RESULT caseC BLOCKED 0" ] || { echo "SELF-TEST FAIL: blocked 解析 ($got)" >&2; rc=1; }

  local n_pass=0 n_fail=0 n_block=2 n_result_parsed n_total_cases=2
  n_result_parsed=$((n_pass + n_fail))
  if [ "$n_block" -eq "$n_total_cases" ] && [ "$n_total_cases" -gt 0 ] && [ "$n_result_parsed" -eq 0 ]; then
    :
  else
    echo "SELF-TEST FAIL: 全 BLOCKED 场景未触发解析失效自检" >&2; rc=1
  fi
  n_pass=1; n_block=1; n_result_parsed=$((n_pass + n_fail))
  if [ "$n_block" -eq "$n_total_cases" ] && [ "$n_result_parsed" -eq 0 ]; then
    echo "SELF-TEST FAIL: 有 PASS 时误报解析失效" >&2; rc=1
  fi

  echo "SELF-TEST fixtures 保留在 $d（3 例，便于复核）"
  [ "$rc" -eq 0 ] && echo "SELF-TEST OK（pass 解析 / 空日志 / blocked + 自检逻辑双向）"
  return "$rc"
}

log() { printf '[vendor_tb] %s\n' "$*" >&2; }
usage() { sed -n '2,28p' "$SELF" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --local) LOCAL=1 ;;
    --probes) PROBES=1 ;;
    --self-test) SELF_TEST=1 ;;
    --strict-shadow) SHADOW=1 ;;
    --no-submit) SUBMIT=0 ;;
    --jobs) shift; NJOBS=$1 ;;
    --jobs=*) NJOBS=${1#--jobs=} ;;
    --max-cycles) shift; MAX_CYCLES=$1 ;;
    --max-cycles=*) MAX_CYCLES=${1#--max-cycles=} ;;
    --cases) shift; CASES=$1 ;;
    --cases=*) CASES=${1#--cases=} ;;
    --crt0=*) CRTC0=${1#--crt0=} ;;
    --plusarg=*) EXTRA_PLUS="$EXTRA_PLUS ${1#--plusarg=}" ;;
    --host=*) HOST=${1#--host=} ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg $1" >&2; usage; exit 2 ;;
  esac
  shift
done

if [ "$SELF_TEST" -eq 1 ]; then
  self_test_parse
  exit $?
fi

# 严格/宽松口径在参数解析后才确定
EXTRA_ARGS="$EXTRA_PLUS"
[ "$SHADOW" -eq 0 ] && EXTRA_ARGS="+no_shadow_prf$EXTRA_PLUS"

# 输出目录：探针模式默认落 logs/vendor_tb/probes/（不覆盖 全量例主报告 latest）
if [ -z "$OUT_SET" ] && [ "$PROBES" -eq 1 ]; then
  OUT=logs/vendor_tb/probes/run-$TS
  LATEST=logs/vendor_tb/probes/latest
elif [ -z "$OUT_SET" ] && [ -n "$CASES" ]; then
  # 子集跑（--cases）默认落独立目录：主 latest 只保留"全 全量例"的报告，
  # 避免别人的单例复跑把 全量例结论覆盖掉
  OUT=logs/vendor_tb/subset/run-$TS
  LATEST=logs/vendor_tb/subset/latest
elif [ -n "$OUT_SET" ]; then
  LATEST=$OUT/latest
else
  OUT=logs/vendor_tb/run-$TS
  LATEST=logs/vendor_tb/latest
fi

mkdir -p "$OUT" "$LATEST" "$BUILDDIR" "$OUT/args"
if [ "$PROBES" -eq 1 ]; then
  # 台账探针模式：用例集固定为 4 个探针（--cases 可再收窄），默认周期降到 50000
  if [ -n "$CASES" ]; then
    IFS=',' read -r -a RUN_CASES <<< "$CASES"
  else
    RUN_CASES=("${PROBE_ORDER[@]}")
  fi
  [ "$MAX_CYCLES" = "0x3000000" ] && MAX_CYCLES=50000
elif [ -n "$CASES" ]; then
  IFS=',' read -r -a RUN_CASES <<< "$CASES"
else
  RUN_CASES=("${CASE_ORDER[@]}")
fi

# 每例 plusarg 落文件（两通道共用；便于人工核对/复现）
for c in "${RUN_CASES[@]}"; do
  printf '%s' "${CASE_ARGS[$c]-}" > "$OUT/args/$c.txt"
done
# 自检（2026-11-24）：凡 `CASE_ARGS` 有内容的用例，args 文件必须非空——否则
# `+require_claim` 这类检查会被静默关掉，PASS 变成空判（plic_int/sleep 曾如此）。
for c in "${RUN_CASES[@]}"; do
  want=${CASE_ARGS[$c]-}
  got=$(cat "$OUT/args/$c.txt" 2>/dev/null || true)
  if [ -n "$want" ] && [ -z "$got" ]; then
    echo "[vendor_tb] FATAL: $c 的 CASE_ARGS 非空但 args/$c.txt 为空（plusarg 未落盘）" >&2
    exit 2
  fi
done

# ---- 1) 编译全部用例 --------------------------------------------------------
# 官方 crt0 冻结护栏（2026-11-25）：全量例共用 verification/tb/vendor/crt0_hp.s。解析**紧邻 `csrs mhint` 之前**
# 的那条 `li x3,<imm>`，其 bit0 必须为 0（LPE 关）。为性能打开 LPE 会让整套官方时序漂移、
# 历史 PASS 与默认态对照全部作废；需要“软件置位态”时只在 CoreMark 启动段置位并单独记档。
if [ -f "$ROOT/verification/tb/vendor/crt0_hp.s" ]; then
  mh_imm=$(python3 - "$ROOT/verification/tb/vendor/crt0_hp.s" <<'PYEOF'
import re, sys
lines = open(sys.argv[1], errors="replace").read().splitlines()
imm = None
for i, l in enumerate(lines):
    if not re.search(r"\bcsrs\s+mhint\b", l, re.I):
        continue
    # 只允许注释/空行夹在中间（防止误取别处的 li x3）
    j = i - 1
    while j >= 0 and (not lines[j].strip() or lines[j].lstrip().startswith("#") or lines[j].lstrip().startswith("//")):
        j -= 1
    if j >= 0:
        m = re.search(r"^\s*li\s+x3\s*,\s*(0x[0-9a-fA-F]+|\d+)\s*(?:#.*)?$", lines[j], re.I)
        if m:
            imm = int(m.group(1), 0)
    break
print("" if imm is None else hex(imm))
PYEOF
)
  if [ -n "$mh_imm" ]; then
    if [ "$(( mh_imm & 1 ))" != "0" ]; then
      log "FATAL: verification/tb/vendor/crt0_hp.s 的 mhint 初值 $mh_imm 置了 bit0（LPE），官方默认态证据会失效；见 utils/README.md 官方 crt0 冻结规则"
      exit 2
    fi
    log "crt0 护栏: mhint 初值 $mh_imm（期望 0x6e30c，bit0=0，LPE 关）✓"
  else
    log "crt0 护栏: 未解析到 mhint 初值（跳过）"
  fi
fi

log "编译 ${#RUN_CASES[@]} 例（crt0=$CRTC0）"
declare -A BUILD_RC=()
for c in "${RUN_CASES[@]}"; do
  if bash verification/tb/vendor/build_case.sh "$c" --crt0="$CRTC0" --out="$BUILDDIR/$c" \
        > "$OUT/build-$c.log" 2>&1; then
    BUILD_RC[$c]=0
  else
    BUILD_RC[$c]=1
    log "BUILD FAIL $c（$OUT/build-$c.log）"
  fi
done

# ---- 2) 仿真 ---------------------------------------------------------------
sim_local() {
  local sim=$1
  log "本机 Verilator 并行运行 ${#RUN_CASES[@]} 例（jobs=$NJOBS）"
  local list=""
  for c in "${RUN_CASES[@]}"; do
    if [ "${BUILD_RC[$c]}" != "0" ]; then echo "RESULT $c BLOCKED 0" > "$OUT/$c.sim.log"; continue; fi
    list="$list $c"
  done
  run_one() {
    local c=$1
    # 地址图参数来自 build_case.sh 写的 <case>.json（elf2hex.py 的 entry/base）：
    # 高地址迁移链接 = boot 0x8000_0000 / base 0x8000_0000；
    # 厂商地址图（MMU）= boot 0x0 / base 0x0。
    local meta="$BABS/$c/$c.json"
    local boot=0x80000000 hbase=0x80000000
    if [ -f "$meta" ]; then
      read -r boot hbase < <(python3 -c \
        'import json,sys; m=json.load(open(sys.argv[1])); print(hex(m["entry"]), hex(m["base"]))' "$meta")
    fi
    local args=(+case=$c +hex="$BABS/$c/$c.hex" +report="$OUT/$c.report"
                +print="$OUT/$c.print.log" +max_cycles="$MAX_CYCLES" +latency=1
                +boot_pc="$boot" +hex_base="$hbase")
    [ "$SHADOW" -eq 0 ] && args+=(+no_shadow_prf)
    [ -n "$EXTRA_PLUS" ] && args+=($EXTRA_PLUS)
    cargs=$(cat "$OUT/args/$c.txt" 2>/dev/null || true)
    [ -n "$cargs" ] && args+=($cargs)
    # 不需要切换工作目录：+report/+hex 都是绝对路径
    "$sim" "${args[@]}" > "$OUT/$c.sim.log" 2>&1
    echo $? > "$OUT/$c.rc"
  }
  export -f run_one
  # EXTRA_PLUS 必须一并导出：xargs 起的 `bash -c 'run_one {}'` 是新进程，
  # 未 export 时 run_one 内的 $EXTRA_PLUS 为空 ⇒ --plusarg= 在 --local 通道被静默丢弃
  # （远端通道写 args 文件故不受影响；I-481，2026-11-28 由 SoGapFix 实测发现）。
  export ROOT BUILDDIR BABS OUT MAX_CYCLES SHADOW sim EXTRA_PLUS
  printf '%s\n' $list | xargs -P "$NJOBS" -I{} bash -c 'run_one {}'
  for c in $list; do
    log "  $c -> $(grep -oE 'RESULT [^ ]+ [^ ]+ [^ ]+' "$OUT/$c.sim.log" 2>/dev/null | tail -1)"
  done
}

sim_remote() {
  # OFFICIAL_RROOT：远端根的覆盖口（绝对路径原样用）。2026-11-28：远端节点 /home 满盘
  # （写 1 KB 都 ENOSPC）⇒ mkdir 必败、全量例全 BLOCKED；改用 ${EDA_WORKROOT} 这类可写挂载。
  local rrel="${OFFICIAL_RROOT:-Thead/openpif/official-$TS}"
  local rhome; rhome=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" 'echo $HOME' 2>/dev/null) || {
    log "ssh $HOST 不可达"; return 3; }
  local rabs
  case "$rrel" in /*) rabs="$rrel" ;; *) rabs="$rhome/$rrel" ;; esac
  log "同步 -> $HOST:$rrel"
  # 文件表（仿真视图：DC 黑盒桩换成行为模型）
  python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop \
      --include-debug --out "$OUT/filelist.raw.f" > "$OUT/gen_filelist.log" 2>&1 || { log "gen_filelist FAIL"; return 3; }
  awk '/openpif_sram_model_stub\.sv/ { print "rtl/mem/openpif_sram_model.sv"; next } { print }' \
      "$OUT/filelist.raw.f" > "$OUT/filelist.f"
  [ -s "$OUT/filelist.f" ] || { log "filelist 空"; return 3; }

  ssh "$HOST" "mkdir -p '$rabs/rtl' '$rabs/tb/official' '$rabs/tb/core' '$rabs/img' '$rabs/run' '$rabs/args'" \
      >/dev/null 2>&1 || { log "ssh mkdir FAIL"; return 3; }
  rsync -a --delete rtl/ "$HOST:$rabs/rtl/" >/dev/null || { log "rsync rtl FAIL"; return 3; }
  rsync -a verification/tb/vendor/ "$HOST:$rabs/tb/official/" >/dev/null || true
  rsync -a verification/tb/core/openpif_core_dut_rtl.sv verification/tb/core/fe_stream_check.sv "$HOST:$rabs/tb/core/" >/dev/null || true
  rsync -a "$OUT/filelist.f" "$HOST:$rabs/filelist.f" >/dev/null || true
  for c in "${RUN_CASES[@]}"; do
    [ "${BUILD_RC[$c]}" = "0" ] || continue
    rsync -a "$BUILDDIR/$c/$c.hex" "$HOST:$rabs/img/$c.hex" >/dev/null || log "rsync hex $c FAIL"
  done

  cat > "$OUT/remote_job.sh" <<'EOS'
#!/bin/bash
# 远端作业：VCS 编译一次 → 各例并行（各自目录，互不覆盖 run_case.report）
# 用例表/额外 plusarg 都从文件读（bsub -env 的引号在多层 ssh 里不可靠）
set -u
cd "$(dirname "$0")"
source /eda_tools/bashrc_sample >/dev/null 2>&1
module load vcs/V-2023.12-SP2 >/dev/null 2>&1
JOBS=$(tr -dc '0-9' < jobs.txt 2>/dev/null || true); JOBS=${JOBS:-8}
MAXC=$(tr -dc '0-9xXa-fA-F' < maxc.txt 2>/dev/null || true); MAXC=${MAXC:-0x3000000}
CASES=$(tr '\n' ' ' < cases.txt 2>/dev/null || true)
CARGS=$(cat case_arg.txt 2>/dev/null || true)
EXTRA_ARGS=$(cat extra_args.txt 2>/dev/null || true)
echo "REMOTE: CASES=[$CASES] EXTRA=[$EXTRA_ARGS]"
# VCS 视图：存储模型用 initial 预置 ⇒ 与 always_ff 冲突（ICPD）。只在远端副本上把
# rtl/mem/*.sv 的 always_ff 降级为 always（不改仓库 RTL，语义等价）。
# 默认 all：与历史一致（全部 rtl/mem/*.sv）；model：只有 openpif_sram_model.sv
# （其 `initial`+always_ff 是 ICPD 的唯一来源；PRF 阵列 wrapper 本身无 always_ff）。
VCS_VIEW_MEM=${VCS_VIEW_MEM:-all}
if [ "$VCS_VIEW_MEM" = "model" ]; then
  sed -i 's/\balways_ff\b/always/g' rtl/mem/openpif_sram_model.sv
else
  for f in rtl/mem/*.sv; do
    [ -f "$f" ] && sed -i 's/\balways_ff\b/always/g' "$f"
  done
fi
echo "VCS view: mem=$VCS_VIEW_MEM (downgraded files: $( [ "$VCS_VIEW_MEM" = model ] && echo openpif_sram_model.sv || echo 'rtl/mem/*.sv' ))"
# 存储初值：SRAM 行为模型的预置块在 `ifdef SIM` 内（INIT_ZERO=1 → 全 0）。VCS 对
# "initial + always_ff 同驱动一个数组" 报 Error-[ICPD]，所以远端先用 VCS 视图把
# rtl/mem/*.sv 的 always_ff 降级为 always（语义等价，只关掉该检查；与 dc_view.py 的
# 视图思路一致，不改仓库里的 RTL）。
vcs -sverilog -full64 -timescale=1ns/1ps -lca -debug_access+pp +define+SIM \
    $(cat vcsdefs.txt 2>/dev/null || true) \
    +nospecify +notimingchecks +lint=TFIPC-L \
    -f filelist.f tb/official/tb_vendor_core.sv tb/official/vendor_axi_ram.sv \
    -top tb_vendor_core -o simv -l compile.log
echo $? > compile_rc
[ "$(cat compile_rc)" = "0" ] || exit 0
export JOBS MAXC EXTRA_ARGS
# case_arg.txt 每行 "case boot base"（build_case.sh 的 <case>.json 快照）。
printf '%s\n' "$CARGS" | sed '/^$/d' | xargs -P "$JOBS" -I{} bash -c '
  set -- {};
  c=$1; boot=${2:-0x80000000}; hbase=${3:-0x80000000}
  mkdir -p run/$c
  # 2026-11-24 修：原实现在切换目录之后才读 `args/$c.txt`，相对路径已失效且错误被
  # `2>/dev/null` 吞掉 ⇒ 每例的 plusarg 从未注入（plic_int 一直是 plic_src=0 的空判）。
  # 改为切换目录前用仓库相对路径读取（同时兼容旧布局）。
  extra="$EXTRA_ARGS $(cat args/$c.txt 2>/dev/null || cat ../../args/$c.txt 2>/dev/null || true)"
  cd run/$c || exit 1
  ../../simv +vcs+initreg+0 +case=$c +hex=../../img/$c.hex +report=run_case.report \
      +print=print.log +max_cycles=$MAXC +boot_pc=$boot +hex_base=$hbase $extra > sim.log 2>&1
  echo $? > rc
'
EOS
  chmod +x "$OUT/remote_job.sh"
  printf '%s\n' "${RUN_CASES[@]}" > "$OUT/cases.txt"
  # 每例的地址图（boot base）：来自 build_case.sh 的 <case>.json；缺省为迁移链接。
  : > "$OUT/case_arg.txt"
  for c in "${RUN_CASES[@]}"; do
    boot=0x80000000; hbase=0x80000000
    meta="$BABS/$c/$c.json"
    if [ -f "$meta" ]; then
      read -r boot hbase < <(python3 -c \
        'import json,sys; m=json.load(open(sys.argv[1])); print(hex(m["entry"]), hex(m["base"]))' "$meta")
    fi
    printf '%s %s %s\n' "$c" "$boot" "$hbase" >> "$OUT/case_arg.txt"
  done
  printf '%s' "$EXTRA_ARGS" > "$OUT/extra_args.txt"
  # A/B 用 RTL 宏（QY_VCS_DEFINES="+define+IBUF_BYPASS=1 +define+FTQ_FLOW_REG=1"）
  printf '%s' "${QY_VCS_DEFINES:-}" > "$OUT/vcsdefs.txt"
  printf '%s\n' "$NJOBS" > "$OUT/jobs.txt"
  printf '%s\n' "$MAX_CYCLES" > "$OUT/maxc.txt"
  rsync -a "$OUT/remote_job.sh" "$HOST:$rabs/job.sh" >/dev/null || { log "rsync job FAIL"; return 3; }
  rsync -a "$OUT/cases.txt" "$OUT/case_arg.txt" "$OUT/extra_args.txt" \
           "$OUT/jobs.txt" "$OUT/maxc.txt" "$OUT/vcsdefs.txt" "$HOST:$rabs/" >/dev/null \
      || { log "rsync case list FAIL"; return 3; }
  # 每例 plusarg（args/<case>.txt）——本机/VCS 同一份来源；漏传会让 require_claim 失效
  rsync -a "$OUT/args/" "$HOST:$rabs/args/" >/dev/null \
      || { log "rsync args FAIL"; return 3; }

  if [ "$SUBMIT" -eq 0 ]; then log "--no-submit: 远端脚本已生成 $OUT/remote_job.sh"; return 4; fi
  local jid
  jid=$(ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bsub -q $QUEUE -n 4 -R 'span[hosts=1]' -R 'rusage[mem=$MEM]' -cwd $rabs -J qy_official -o $rabs/job.out -e $rabs/job.err -env \"VCS_VIEW_MEM=${VCS_VIEW_MEM:-all}\" ./job.sh" 2>&1 \
        | sed -n 's/Job <\([0-9]*\)>.*/\1/p')
  [ -z "$jid" ] && { log "bsub FAIL"; return 3; }
  log "job $jid 已提交（queue=$QUEUE jobs=$NJOBS max_cycles=$MAX_CYCLES）"
  echo "$jid" > "$OUT/job_id"
  local state start
  start=$(date +%s)
  while :; do
    state=$(ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -noheader $jid 2>/dev/null | awk '{print \$3}'" 2>/dev/null)
    [ -z "$state" ] && break
    case "$state" in DONE|EXIT) break ;; esac
    sleep 20
  done
  sleep 3
  ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bhist -l $jid" > "$OUT/job_$jid.hist" 2>/dev/null || true
  rsync -a "$HOST:$rabs/job.out" "$HOST:$rabs/job.err" "$OUT/" >/dev/null 2>&1 || true
  rsync -a "$HOST:$rabs/compile.log" "$OUT/compile.log" >/dev/null 2>&1 || true
  rsync -a "$HOST:$rabs/compile_rc" "$OUT/compile_rc" >/dev/null 2>&1 || true
  # 告警分诊（**只出报告，不改本通道判据**）：I-129 的根因（IPDW+INAV+PCWM-W，
  # rc=0）就躺在这一份 compile.log 里，留一份 warncheck.md 便于逐例排查。
  if [ -f "$OUT/compile.log" ] && [ -f utils/vcs_warncheck.sh ]; then
      bash utils/vcs_warncheck.sh --log "$OUT/compile.log" --out "$OUT/warncheck.md" \
          >> "$OUT/warncheck.log" 2>&1 || true
      log "warncheck: $(sed -n '1p' "$OUT/warncheck.log" 2>/dev/null)"
  fi
  mkdir -p temp/deleted
  [ -d "$OUT/run" ] && mv -f "$OUT/run" "temp/deleted/off-vcs-run-$(date +%s)" 2>/dev/null
  rsync -a --delete "$HOST:$rabs/run/" "$OUT/run/" >/dev/null 2>&1 || true
  log "job 完成（$(( $(date +%s) - start ))s）"
  return 0
}

if [ "$LOCAL" -eq 1 ]; then
  # 构建/复用 Verilator 二进制（utils/vendor_sim_build.sh 是唯一真源：XINIT/宏注入/
  # 源码指纹判据都在那里；指纹不符时拒绝出结果，I-484）。
  SIMBIN=$(vendor_sim_build "$BUILDDIR" "$OUT/verilator_build.log") || exit 3
  sim_local "$SIMBIN"
  SIM_RC=0
else
  sim_remote
  SIM_RC=$?
fi

# ---- 3) 汇总 ---------------------------------------------------------------
# 收集每例的 RESULT（本机：$OUT/$c.sim.log；远端：$OUT/run/$c/sim.log 或 .rc）
declare -A STATUS N_CYCLES EVIDENCE NOTE RTL_ERR STATUS_ERR_HINT
n_pass=0; n_fail=0; n_block=0; n_na=0
for c in "${RUN_CASES[@]}"; do
  if [ -n "${CASES_NA[$c]+x}" ]; then
    STATUS[$c]="n/a"; EVIDENCE[$c]="${CASES_NA[$c]}"; n_na=$((n_na+1)); continue
  fi
  if [ "${BUILD_RC[$c]}" != "0" ]; then
    STATUS[$c]="BLOCKED"; EVIDENCE[$c]="build: $OUT/build-$c.log"; n_block=$((n_block+1)); continue
  fi
  simlog=""
  if [ -f "$OUT/$c.sim.log" ]; then simlog=$OUT/$c.sim.log
  elif [ -f "$OUT/run/$c/sim.log" ]; then simlog=$OUT/run/$c/sim.log; fi
  if [ -z "$simlog" ]; then
    STATUS[$c]="BLOCKED"; EVIDENCE[$c]="no sim log (compile/cluster)；见 $OUT/compile.log"; n_block=$((n_block+1)); continue
  fi
  line=$(parse_result_line "$c" "$simlog")
  if [ -z "$line" ]; then
    if [ -f "$OUT/compile_rc" ] && [ "$(< "$OUT/compile_rc")" != "0" ]; then
      STATUS[$c]="BLOCKED"; EVIDENCE[$c]="VCS 编译失败；见 $OUT/compile.log"; n_block=$((n_block+1)); continue
    fi
    # RTL 自身的仿真断言（%Error ... Assertion failed）会中止仿真、TB 来不及写 RESULT：
    # 这是被测核的问题，判 FAIL 并记录断言原文
    if grep -qE "Assertion failed" "$simlog"; then
      STATUS[$c]="FAIL"
      NOTE[$c]="RTL assert: $(grep -oE "Assertion failed.*" "$simlog" | head -1 | cut -c1-180)"
      EVIDENCE[$c]="$simlog"
      n_fail=$((n_fail+1)); continue
    fi
    line=$(grep -oE 'TEST (PASS|FAIL)' "$OUT/$c.report" 2>/dev/null | tail -1 || true)
    if [ -n "$line" ]; then
      [ "${line##* }" = "PASS" ] && { STATUS[$c]="PASS"; n_pass=$((n_pass+1)); } || { STATUS[$c]="FAIL"; n_fail=$((n_fail+1)); }
      N_CYCLES[$c]="?"; EVIDENCE[$c]="$simlog"; continue
    fi
    STATUS[$c]="BLOCKED"; EVIDENCE[$c]="$simlog（无 RESULT 行）"; n_block=$((n_block+1)); continue
  fi
  st=$(echo "$line" | awk '{print $3}'); cy=$(echo "$line" | awk '{print $4}')
  N_CYCLES[$c]=$cy
  # 2026-11-25（I-184 教训）：RTL 的 `$error`/断言**不会**让 TB 的 RESULT 变成 FAIL——
  # VCS 只在 sim.log 里打 `Error: "file", line: ...`（文本不是 "Assertion failed"），
  # 旧实现因此把带断言告警的仿真也报成 PASS（实测 run-20261125T010706Z 共 2,695 条）。
  # 现口径：按**消息**（file:line + 文本模板）过 allowlist（utils/vendor_error_allowlist.tsv），
  # 未登记命中 => FAIL；已登记命中数记在 NOTE 的 `rtl_err=` 里。
  # 注意：err_rc 必须每个用例重置（旧实现会沿用上一个用例的 rc，导致 RESULT PASS 的用例被误判 FAIL）
  err_rc=0
  err_out=$(python3 "$ROOT/utils/vendor_err_scan.py" "$simlog" 2>&1) || err_rc=$?
  if [ "$err_rc" != "0" ]; then
    st="FAIL"
    STATUS_ERR_HINT[$c]="rtl_err_unreg: $(printf '%s' "$err_out" | sed -n '2p' | sed 's/^ *//' | cut -c1-130)"
    NOTE[$c]="${STATUS_ERR_HINT[$c]}"
  else
    RTL_ERR[$c]=$(printf '%s' "$err_out" | sed -n 's/.*rtl_err_ok: \([0-9][0-9]*\) allowlisted.*/\1/p' | head -1)
    RTL_ERR[$c]=${RTL_ERR[$c]:-0}
  fi
  # NOTE 覆写保护（2026-11-25）：只有在 REASON 非空时才覆盖，否则会把“断言让它红”的说明冲掉；
  # 同时把 allowlist 命中计数与未登记消息首行拼进 note，报告里能看出是哪条断言判的红。
  reason=$(grep -oE "^REASON .*" "$simlog" | tail -1 | cut -c8-140 || true)
  [ -n "$reason" ] && NOTE[$c]="$reason"
  if [ "${RTL_ERR[$c]:-0}" != "0" ]; then
    NOTE[$c]="${NOTE[$c]:-} rtl_err=${RTL_ERR[$c]}(allowlisted)"
  fi
  if [ "${STATUS_ERR_HINT[$c]:-}" != "" ] && [ -z "${NOTE[$c]:-}" ]; then
    NOTE[$c]="${STATUS_ERR_HINT[$c]}"
  fi
  if [ "$st" = "PASS" ]; then STATUS[$c]="PASS"; n_pass=$((n_pass+1));
  elif [ "$st" = "FAIL" ]; then STATUS[$c]="FAIL"; n_fail=$((n_fail+1));
  else STATUS[$c]="BLOCKED"; n_block=$((n_block+1)); fi
  # crt0 __fail 只是**机制**：把导致陷入的那条非法指令的 PC 一并记下来
  if [ "${STATUS[$c]-}" = "FAIL" ] && [ "${NOTE[$c]-}" = "crt0 __fail" ]; then
    # 首个"单 cause 异常"（cause 2..15；中断是 0x8000_0000_0000_000b 不会误配）
    tr=$(grep -oE "fault_pc=[0-9a-f]+ cause=000000000000000[2-9a-f]" "$simlog" | head -1 || true)
    if [ -n "$tr" ]; then
      pcv=$(echo "$tr" | sed 's/fault_pc=0*//; s/ cause=.*//')
      ccv=$(echo "$tr" | sed 's/.*cause=//')
      NOTE[$c]="crt0 __fail ← trap cause=0x$ccv @0x$pcv"
    fi
  fi
  EVIDENCE[$c]=$simlog
done

# 探针判定：print.log 逐字节 == 期望流，且 RESULT=PASS
n_probe_ok=0; n_probe_bad=0
declare -A PROBE_GOT PROBE_VERDICT
if [ "$PROBES" -eq 1 ]; then
  for c in "${RUN_CASES[@]}"; do
    plog=""
    [ -f "$OUT/$c.print.log" ] && plog=$OUT/$c.print.log
    [ -z "$plog" ] && [ -f "$OUT/run/$c/print.log" ] && plog=$OUT/run/$c/print.log
    PROBE_GOT[$c]=$( [ -n "$plog" ] && printf '%s' "$(< "$plog")" || printf '<missing>' )
    if [ "${STATUS[$c]-}" = "PASS" ] && [ "${PROBE_GOT[$c]}" = "${PROBE_EXPECT[$c]-<no-expect>}" ]; then
      PROBE_VERDICT[$c]="OK"; n_probe_ok=$((n_probe_ok+1))
    else
      PROBE_VERDICT[$c]="RED"; n_probe_bad=$((n_probe_bad+1))
    fi
  done
fi

SUM=$OUT/summary.md
{
  echo "# vendor_tb @ OPENPIF — $TS（${#RUN_CASES[@]} 例）"
  echo
  echo "- 入口：\`bash utils/run_vendor_tb.sh$( [ "$LOCAL" -eq 1 ] && echo ' --local'; )\`"
  echo "- 仿真器：$( [ "$LOCAL" -eq 1 ] && echo 'Verilator' || echo "VCS @ $HOST (LSF)")"
  # I-517：每例 ELF sha256 —— 否则"换了镜像"导致的拍数差无法自证（`.text` 布局对拍数敏感 ±9%）。
  echo "- 每例 ELF sha256（前 12 位）："
  echo '```'
  for _c in "${RUN_CASES[@]}"; do
    _e="$BUILDDIR/$_c/$_c.elf"
    if [ -f "$_e" ]; then
      printf '%s %s\n' "$(sha256sum "$_e" | cut -c1-12)" "$_c"
    else
      printf '%s %s\n' "MISSING" "$_c"
    fi
  done
  echo '```'
  if [ "$LOCAL" -eq 1 ]; then
    # I-484：证据必须能自证"跑的二进制 = 当前树源码"，否则 PASS 不能代表本轮 RTL
    echo "- 源码指纹：\`src_fp=${VFP:-?}\`（\`$(dirname "${SIMBIN:-/dev/null}")/.src_fp\`）· 编译日志：\`${OUT:-?}/verilator_build.log\`"
  fi
  echo "- DUT：\`openpif_core_top\`（真核直连，单 hart；直连才能注入 MEIP/SEIP/MTIP/STIP 与 mtime）"
  echo "- TB：\`verification/tb/vendor/tb_vendor_core.sv\` + \`vendor_axi_ram.sv\`（厂商 tb.v 协议转写）"
  echo "- 镜像：默认 \`verification/tb/vendor/linker_hp.lcf\`（+0x8000_0000）；**厂商地址图**用例用 \`verification/tb/vendor/linker_hp_low.lcf\`（0x0 = 厂商 \`tests/lib/linker.lcf\` 的 ORIGIN）；每例实际 boot/base 见 \`case_arg.txt\`（来自 build 的 \`<case>.json\`）；启动文件 \`crt0_hp.s\`"
  echo "- 用例集：$(printf '%s ' "${RUN_CASES[@]}" | cut -c1-200)"
  echo "- max_cycles：$MAX_CYCLES（厂商 MAX_RUN_TIME=0x3000000）"
  echo "- printf 流判据：\`logs/vendor_tb/probes/PROBES.md\`（探针的 print.log 期望流）"
  echo
  echo "PASS=$n_pass"
  echo "FAIL=$n_fail"
  echo "BLOCKED=$n_block"
  echo "n/a=$n_na"
  # 解析自检（I-233）：若全部 BLOCKED 且拿不到任何 RESULT 行，几乎一定是解析环境问题
  # （例如 rg 在 nohup/子进程不可用），而不是 RTL/TB 的问题。宁可报错也不要静默给结论。
  n_result_parsed=$((n_pass + n_fail))
  n_total_cases=${#RUN_CASES[@]}
  if [ "$n_block" -eq "$n_total_cases" ] && [ "$n_total_cases" -gt 0 ] && [ "$n_result_parsed" -eq 0 ]; then
    echo "ERROR: vendor_tb 解析自检失败：全部 $n_total_cases 例 BLOCKED 且未解析到任何 RESULT 行。" >&2
    echo "       先确认文本解析工具可用（POSIX -E 分支），再 bloc 单例：$OUT/<case>.sim.log 尾部：" >&2
    for f in "$OUT"/*.sim.log; do [ -f "$f" ] && { echo "---- $(basename "$f") ----" >&2; tail -5 "$f" >&2; }; break; done
    exit 2
  fi
  echo
  # VCS 通道状态单列（I-102：干净树 VCS 编译被 core_top 的 I-98 探针 ICPD 挡住）。
  # 这一行**不参与** BLOCKED 计数：本报告的 PASS/FAIL 来自实际跑完的那条通道。
  if [ "$LOCAL" -eq 1 ]; then
    echo "VCS_CHANNEL=not-run (Verilator-only report; run without --local for 远端节点 VCS; VCS channel NOT counted in BLOCKED)"
  elif [ -f "$OUT/compile_rc" ] && [ "$(< "$OUT/compile_rc")" != "0" ]; then
    echo "VCS_CHANNEL=blocked（compile_rc=$(< "$OUT/compile_rc")；见 compile.log；I-102）"
  else
    echo "VCS_CHANNEL=ok（远端节点 VCS，一次编译 + 并行仿真）"
  fi
  echo
  if [ "$PROBES" -eq 1 ]; then
    if [ "$n_probe_bad" -eq 0 ]; then echo "PROBES=OK（$n_probe_ok/$n_probe_ok）"; else echo "PROBES=RED（ok=$n_probe_ok red=$n_probe_bad）"; fi
    echo
    echo "| probe | expected stream | got stream | RESULT | verdict |"
    echo "|---|---|---|---|---|"
    for c in "${RUN_CASES[@]}"; do
      echo "| $c | \`${PROBE_EXPECT[$c]-—}\` | \`${PROBE_GOT[$c]-—}\` | ${STATUS[$c]} | ${PROBE_VERDICT[$c]} |"
    done
    echo
    echo "判据说明：\`verification/tb/vendor/cases/PROBES.md\`（严格/宽松口径、失败流定位表）。"
    echo
  fi
  # @spec-why 官方证据必须自带 RTL 指纹：summary 原来只有时间戳，"19/0/0 属于哪棵树"只能靠时间推断，
  # 而 ACT 是按 fp 机检的（2026-11-28 落地账核对时踩到）。这里写 utils/rtl_fingerprint.sh 的值，
  # main_advance 会拿它与目标树比对。
  OFFICIAL_FP=$(bash "$(dirname "$0")/rtl_fingerprint.sh" 2>/dev/null | tail -1)
  echo "- RTL fp: \`${OFFICIAL_FP:-unknown}\`（\`utils/rtl_fingerprint.sh\`，静止树口径）"
  echo
  echo "| case | status | cycles | reason / note | evidence |"
  echo "|---|---|---|---|---|"
  for c in "${RUN_CASES[@]}"; do
    echo "| $c | ${STATUS[$c]} | ${N_CYCLES[$c]:-—} | ${NOTE[$c]:-—} | ${EVIDENCE[$c]} |"
  done
} > "$SUM"

cp -f "$SUM" "$LATEST/summary.md"
# 证据也复制到 latest（体积可控：只留 sim.log/report）
mkdir -p "$LATEST/evidence"
for c in "${RUN_CASES[@]}"; do
  for f in "$OUT/$c.sim.log" "$OUT/run/$c/sim.log" "$OUT/$c.report" "$OUT/run/$c/run_case.report" "$OUT/$c.print.log" "$OUT/run/$c/print.log"; do
    [ -f "$f" ] && cp -f "$f" "$LATEST/evidence/$(echo "$f" | sed "s#^$OUT/##; s#/#_#g")"
  done
done
[ -f "$OUT/compile.log" ] && cp -f "$OUT/compile.log" "$LATEST/compile.log"

log "PASS=$n_pass FAIL=$n_fail BLOCKED=$n_block n/a=$n_na -> $LATEST/summary.md"
[ "$SIM_RC" = "4" ] && exit 0
if [ "$PROBES" -eq 1 ]; then
  [ "$n_probe_bad" -eq 0 ] && exit 0
  exit 1
fi
[ "$n_fail" = "0" ] && [ "$n_block" = "0" ] && exit 0
exit 1
