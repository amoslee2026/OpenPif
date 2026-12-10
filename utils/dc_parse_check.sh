#!/usr/bin/env bash
# dc_parse_check.sh — **DC analyze-only 语法门**（远端节点 + LSF）：全量 RTL 只做 `analyze`，
# 不 elaborate / 不 link / 不 compile，把 DC 的 **SV parser 级错误（VER-xxx）** 在分钟级
# 暴露出来，替代"等块级 DC 数小时"才发现语法错。
#
# 为什么需要（2026-12 两次连击）：
#   * `VER-721`（module input 端口带默认值）：Verilator lint 全绿，stock DC analyze 直接 Error；
#   * `VER-294`（函数调用结果位选 `f(x)[3:0]`、`int` 循环变量位选 `m[3:0]`）：同上，
#     VCS/Verilator 都收，DC 的 SV parser 不收。
#   两者都只在 DC 前端解析阶段报，与 elab/compile 无关 ⇒ 只跑 analyze 就够，且几分钟内出结论。
#
# 判据：日志里 `Error:` 行（`(VER-xxx)` 为主）。**不**看 Warning（VER 也有 warning 级，不进 errors）。
#
# 用法
#   bash utils/dc_parse_check.sh                       # 默认：全量 filelist → 远端节点 analyze → logs/dc_parse/
#   bash utils/dc_parse_check.sh --local-tcl           # 只生成 tcl/run.sh，不连远端（审阅或手工跑）
#   bash utils/dc_parse_check.sh --filelist F          # 用现成文件表（默认由 utils/synth/gen_filelist.py 生成）
#   bash utils/dc_parse_check.sh --sram-view blackbox  # SRAM 阵列按宏视图（默认即 blackbox；flop 仅供存储器内部时序验证）
#   bash utils/dc_parse_check.sh --out logs/dc_parse_x --timeout 900 --tag MyAgent
#   DC_PARSE_DEFINES="SYNTHESIS MY_MACRO=1" bash utils/dc_parse_check.sh
#
# 产物（默认 logs/dc_parse/）
#   filelist.f       本次喂给 analyze 的文件表（gen_filelist.py 生成或 --filelist 拷贝）
#   dc_parse.tcl     实际执行的 tcl（analyze-only；`--local-tcl` 也可拿到）
#   run.sh           远端作业脚本（bashrc_sample → module load DC → dc_shell -f）
#   run.log          dc_shell 输出（判据来源）
#   latest.report    `errors=N` + 首 20 条 `VER-` 行 + 状态/耗时（人读汇总）
#   local/           `--local-tcl` 时生成，不提交远端
#
# 退出码：0 = 0 error（可进下一步）；1 = 有 VER- 错误 / TIMEOUT；2 = 用法；3 = 环境/提交失败。
# 耗时：全量 265 文件 analyze 约 1–3 min（DC 会话本身 ~20 s 起，按文件线性增长）；
#       15 min（DC_PARSE_TIMEOUT）到点 bkill 并在报告写 status=TIMEOUT。
#
# 与 dc_synth.sh / dc_run.sh 的关系：本脚本复用同一套远端机制（ssh + rsync + LSF bsub、
# `../../src/` 相对路径、remote root 按 agent 隔离），但**不取 DC 并发槽位**：analyze 只用
# dc_shell 本体（seat 占用秒级到分钟级），要排队等槽位反而把"提前暴露"变成"再等几小时"。
# 若确实要和长作业串行，用 `bash utils/dc_run.sh <Agent> -- bash utils/dc_parse_check.sh`。
set -uo pipefail

_self="${BASH_SOURCE[0]:-$0}"
[ -f "$_self" ] || _self="utils/dc_parse_check.sh"
ROOT=$(realpath -m "$(dirname "$_self")/..")
cd "$ROOT" || exit 2
. "$ROOT/utils/paths.sh"
# EDA 工具/模块名的唯一来源（AGENTS.md §7 第 11 条）；缺文件时用本脚本缺省。
if [ -f "$ROOT/config/eda_tools.sh" ]; then . "$ROOT/config/eda_tools.sh"; fi

log(){ printf '[dc_parse] %s\n' "$*" >&2; }
die(){ local msg=$1 code=${2:-3}; log "$msg"; exit "$code"; }

HOST=${DC_HOST:-${EDA_REMOTE_HOST:-${EDA_NODE:-远端节点}}}
MODULE=${DC_MODULE:-${EDA_DC_MODULE:-dc/V-2023.12-SP5}}
QUEUE=${DC_PARSE_QUEUE:-rhel8}
MEM=${DC_PARSE_MEM:-8000}
TIMEOUT=${DC_PARSE_TIMEOUT:-900}
DEFINES=${DC_PARSE_DEFINES:-SYNTHESIS}
SRC_BASE=../../src
LOCAL_TCL=0
SRAM_VIEW=flop
FILELIST=""
OUT_RAW=logs/dc_parse
TAG=${AGENT_TAG:-dcparse}

usage(){
  sed -n '2,40p' "$ROOT/utils/dc_parse_check.sh" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --filelist)  FILELIST=${2:?--filelist needs a path}; shift 2 ;;
    --out)       OUT_RAW=${2:?--out needs a path}; shift 2 ;;
    --local-tcl) LOCAL_TCL=1; shift ;;
    --sram-view) SRAM_VIEW=${2:?--sram-view needs flop|blackbox}; shift 2 ;;
    --src-base)  SRC_BASE=${2:?--src-base needs a path}; shift 2 ;;
    --define|--defines) DEFINES=${2:?--define needs a value}; shift 2 ;;
    --timeout)   TIMEOUT=${2:?--timeout needs seconds}; shift 2 ;;
    --tag)       TAG=${2:?--tag needs a value}; shift 2 ;;
    -h|--help)   usage; exit 0 ;;
    *) log "unknown argument: $1"; usage; exit 2 ;;
  esac
done

case "$SRAM_VIEW" in flop|blackbox) ;; *) die "--sram-view must be flop|blackbox (got $SRAM_VIEW)" 2 ;; esac
case "$TIMEOUT" in ''|*[!0-9]*) die "--timeout must be an integer (got $TIMEOUT)" 2 ;; esac
case "$TAG" in ''|*[!A-Za-z0-9_.-]*) TAG=$(printf '%s' "$TAG" | tr -c 'A-Za-z0-9_.-' '_'); [ -n "$TAG" ] || TAG=dcparse ;; esac

OUT=$(qy_path "$OUT_RAW" logs/dc_parse) || { log "bad --out: $OUT_RAW"; exit 2; }
mkdir -p "$OUT" || die "cannot create $OUT"
FL_NAME="dcparse_${TAG}.f"          # 远端 src/ 下的文件表名（按 tag 分名，避免并发互相覆盖）

# ---- 1) 文件表 ---------------------------------------------------------------
if [ -z "$FILELIST" ]; then
  log "gen filelist: utils/synth/gen_filelist.py --sram-view $SRAM_VIEW"
  python3 "$ROOT/utils/synth/gen_filelist.py" --out "$OUT/filelist.f" --sram-view "$SRAM_VIEW" \
    || die "gen_filelist.py failed" 3
  FILELIST="$OUT/filelist.f"
else
  [ -f "$FILELIST" ] || die "filelist not found: $FILELIST" 2
  [ "$(realpath -m "$FILELIST")" = "$(realpath -m "$OUT/filelist.f")" ] || cp "$FILELIST" "$OUT/filelist.f"
  FILELIST="$OUT/filelist.f"
fi
NFILES=$(awk '{ sub(/#.*/, ""); if ($0 ~ /[^ \t]/) n++ } END { print n+0 }' "$FILELIST")
[ "$NFILES" -gt 0 ] || die "filelist is empty: $FILELIST" 3

# ---- 2) tcl / run.sh 生成 ----------------------------------------------------
# 注意：下面 heredoc **不加引号** ⇒ tcl 变量必须写成 \$（只有 $SRC_BASE/$DEFINES/... 由 bash 展开）。
gen_tcl(){ # $1 out  $2 default_src  $3 default_fl
  local out=$1 dsrc=$2 dfl=$3
  cat > "$out" <<EOF
# dc_parse.tcl — 由 utils/dc_parse_check.sh 生成（analyze-only 语法门；勿手改）
# 判据：日志里 \`Error: ... (VER-xxx)\`；不 elaborate / 不 link / 不 compile。
# 可用环境变量覆盖：DC_PARSE_SRC（RTL 根）/ DC_PARSE_FL（文件表路径）。
set_app_var sh_enable_page_mode false
define_design_lib WORK -path ./WORK
set _src "$dsrc"
set _fl  "$dfl"
if {[info exists env(DC_PARSE_SRC)]} { set _src \$env(DC_PARSE_SRC) }
if {[info exists env(DC_PARSE_FL)]}  { set _fl  \$env(DC_PARSE_FL)  }
set search_path [list . \$_src \$_src/rtl \$_src/utils/synth]
# analyze 不 link；把 link_library 置 "\*" 只为免掉 "Can't read link_library file" 噪声告警
set link_library "*"
set _defs [list $DEFINES]
puts "PARSE-BEGIN src=\$_src fl=\$_fl defines=[list $DEFINES]"
set files [list]
set fh [open \$_fl r]
while {[gets \$fh line] >= 0} {
  set line [string trim \$line]
  if {\$line ne "" && [string index \$line 0] ne "#"} { lappend files \$line }
}
close \$fh
set _n 0
foreach f \$files {
  incr _n
  if {[catch {analyze -format sverilog -define \$_defs "\$_src/\$f"} msg]} {
    # 空 msg = dc_shell 被 bkill 打断（日志里有 INT-2）：立即停，否则剩余文件全部秒失败、
    # 报告会变成几百条假 ANALYZE-FAIL（2026-12-05 实测 224 条）。
    if {\$msg eq ""} { puts "PARSE-INTERRUPTED at \$f"; break }
    puts "ANALYZE-FAIL: \$f: \$msg"
  }
}
puts "PARSE-DONE files=\$_n"
EOF
}

gen_run_sh(){ # $1 out  $2 remote_run_dir
  local out=$1 rdir=$2
  {
    echo '#!/bin/bash'
    echo '# 由 utils/dc_parse_check.sh 生成：站点 module + dc_shell -f（stock backend）'
    echo 'source /eda_tools/bashrc_sample >/dev/null 2>&1 || { echo "[parse] bashrc_sample failed"; exit 90; }'
    echo "module load $MODULE >/dev/null 2>&1 || { echo \"[parse] module load $MODULE failed\"; exit 90; }"
    echo 'command -v dc_shell >/dev/null 2>&1 || { echo "[parse] dc_shell not in PATH"; exit 91; }'
    echo "cd \"$rdir\" || exit 90"
    echo 'dc_shell -f dc_parse.tcl > run.log 2>&1'
    echo 'rc=$?'
    echo 'echo "RC=$rc" >> run.log'
    echo 'exit $rc'
  } > "$out"
  chmod +x "$out"
}

# ---- 3) --local-tcl：只生成，不连远端 ---------------------------------------
if [ "$LOCAL_TCL" = 1 ]; then
  L="$OUT/local"
  mkdir -p "$L"
  cp "$FILELIST" "$L/$FL_NAME"
  # 本地视角：RTL 根默认 = 本 worktree 根，文件表 = 同目录副本；绝对路径保证可从任意 cwd 起。
  gen_tcl "$L/dc_parse.tcl" "$ROOT" "$L/$FL_NAME"
  gen_run_sh "$L/run.sh" "$L"
  log "local-tcl: $L/dc_parse.tcl (src=$ROOT, fl=$L/$FL_NAME, defines=$DEFINES files=$NFILES)"
  log "local-tcl: run.sh 亦已生成（需要本机/远端有 dc_shell 时才可直接跑）"
  printf '%s\n' "$L/dc_parse.tcl"
  exit 0
fi

# ---- 4) 远端准备 -------------------------------------------------------------
ssh_do(){ ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" "$1"; }
printf '[dc_parse] preflight: ssh %s\n' "$HOST" >&2
RUSER=$(ssh_do 'id -un' 2>/dev/null) || die "ssh $HOST failed (BatchMode)" 3
RUSER=${RUSER%%$'\n'*}
RABS=${DC_PARSE_RROOT:-${EDA_WORKROOT:-$HOME/eda/<EDA_USER>}/$RUSER/pd/designs/openpif_parsecheck_$TAG}
RUN_DIR="$RABS/run/$TAG"
log "remote root: $HOST:$RABS (user=$RUSER, tag=$TAG)"

ssh_do "mkdir -p '$RABS/src/rtl' '$RABS/src/utils/synth' '$RUN_DIR'" || die "mkdir remote failed" 3
# 上一轮产物滚到 prev/<ts>/（保留 WORK 也一起搬走 ⇒ 每轮 analyze 都是干净 WORK，
# 避免"上一轮已 analyze 的包"残留掩盖本轮文件表删掉的模块）
if ssh_do "test -d '$RUN_DIR' && ls -A '$RUN_DIR' | grep -q ." >/dev/null 2>&1; then
  ssh_do "p='$RUN_DIR/prev/$(date +%s)'; mkdir -p \"\$p\" && mv '$RUN_DIR'/*.tcl '$RUN_DIR'/run.sh '$RUN_DIR'/run.log '$RUN_DIR'/WORK \"\$p\"/ 2>/dev/null; true"
fi

log "sync rtl -> $HOST:$RABS/src/rtl"
rsync -a --delete --exclude 'temp/' "$ROOT/rtl/" "$HOST:$RABS/src/rtl/" || die "rsync rtl failed" 3
rsync -a "$ROOT/utils/synth/" "$HOST:$RABS/src/utils/synth/" || die "rsync utils/synth failed" 3
if [ "$SRAM_VIEW" = blackbox ] && [ -d "$ROOT/logs/synth/sram_blackbox" ]; then
  ssh_do "mkdir -p '$RABS/src/logs/synth/sram_blackbox'"
  rsync -a --delete "$ROOT/logs/synth/sram_blackbox/" "$HOST:$RABS/src/logs/synth/sram_blackbox/" \
    || die "rsync sram_blackbox failed" 3
fi
rsync -a "$FILELIST" "$HOST:$RABS/src/$FL_NAME" || die "rsync filelist failed" 3

gen_tcl "$OUT/dc_parse.tcl" "$SRC_BASE" "$SRC_BASE/$FL_NAME"
gen_run_sh "$OUT/run.sh" "$RUN_DIR"
rsync -a "$OUT/dc_parse.tcl" "$HOST:$RUN_DIR/dc_parse.tcl" || die "rsync tcl failed" 3
rsync -a "$OUT/run.sh" "$HOST:$RUN_DIR/run.sh" || die "rsync run.sh failed" 3
ssh_do "chmod +x '$RUN_DIR/run.sh'" || die "chmod remote run.sh failed" 3

# ---- 5) 提交 + 轮询（本脚本自己盯超时；不用 bsub -K，超时要能 bkill）--------
JOB="openpif_parse_$TAG"
log "submit: bsub -q $QUEUE -n 1 (job=$JOB)"
jid=$(ssh_do "source /eda_tools/bashrc_sample >/dev/null 2>&1; bsub -q $QUEUE -n 1 -R 'rusage[mem=$MEM]' -R 'order[r15s]' -cwd '$RUN_DIR' -J '$JOB' -oo '$RUN_DIR/lsf.out' -eo '$RUN_DIR/lsf.err' ./run.sh" 2>&1 \
      | sed -n 's/.*Job <\([0-9][0-9]*\)>.*/\1/p' | head -1)
[ -n "$jid" ] || die "bsub failed (see $HOST:$RUN_DIR/lsf.out)" 3
log "job=$jid submitted; waiting (timeout ${TIMEOUT}s)"
T0=$(date +%s); TIMEOUT_HIT=0
while :; do
  st=$(ssh_do "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -noheader -o stat '$jid' 2>/dev/null" 2>/dev/null | tr -d ' \r\n')
  case "$st" in
    PEND|RUN|PSUSP|USUSP|SSUSP|WAIT|PROV) ;;
    *) break ;;                      # 空/DONE/EXIT/UNKWN 一律落到日志判读
  esac
  ELAPSED=$(( $(date +%s) - T0 ))
  if [ "$ELAPSED" -ge "$TIMEOUT" ]; then
    TIMEOUT_HIT=1
    log "TIMEOUT ${TIMEOUT}s -> bkill $jid"
    ssh_do "source /eda_tools/bashrc_sample >/dev/null 2>&1; bkill '$jid'" >/dev/null 2>&1
    for _ in $(seq 1 12); do
      st=$(ssh_do "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -noheader -o stat '$jid' 2>/dev/null" 2>/dev/null | tr -d ' \r\n')
      [ -z "$st" ] && break
      sleep 5
    done
    break
  fi
  sleep 10
done
ELAPSED=$(( $(date +%s) - T0 ))
log "job $jid finished (or timed out) in ${ELAPSED}s; pulling run.log"

rsync -a "$HOST:$RUN_DIR/run.log" "$OUT/run.log" 2>/dev/null || true
rsync -a "$HOST:$RUN_DIR/lsf.out" "$OUT/lsf.out" 2>/dev/null || true
rsync -a "$HOST:$RUN_DIR/lsf.err" "$OUT/lsf.err" 2>/dev/null || true

# ---- 6) 判据：analyze 日志里的 Error 行 --------------------------------------
T="$OUT/.parse"
mkdir -p "$T"
: > "$T/ver.txt"; : > "$T/other.txt"; : > "$T/tclfail.txt"; : > "$T/count"
if [ -f "$OUT/run.log" ]; then
  awk -v lim=20 '
    /^[[:space:]]*Error:/ {
      if (index($0, "(VER-") > 0) { if (!seen[$0]++) { nver++; if (nver <= lim) print $0 > VERF } }
      else                         { if (!oseen[$0]++) { noth++; if (noth <= 5) print $0 > OTHF } }
      next
    }
    /^ANALYZE-FAIL:/ { if (!fseen[$0]++) { nfail++; if (nfail <= 5) print $0 > FF } }
    END { printf "%d %d %d\n", nver+0, noth+0, nfail+0 > CNT }
  ' VERF="$T/ver.txt" OTHF="$T/other.txt" FF="$T/tclfail.txt" CNT="$T/count" "$OUT/run.log"
else
  printf '0 0 0\n' > "$T/count"
fi
read -r NVER NOTH NFAIL < "$T/count"
ERRORS=$(( NVER + NOTH + NFAIL ))
RC_LINE=$(sed -n '/^RC=/p' "$OUT/run.log" 2>/dev/null | head -1)
DONE_LINE=$(sed -n '/^PARSE-DONE/p' "$OUT/run.log" 2>/dev/null | head -1)
TRUNC=$(awk '/\(VER-40\)/ { n++ } END { print n+0 }' "$OUT/run.log" 2>/dev/null); TRUNC=${TRUNC:-0}

if [ "$TIMEOUT_HIT" = 1 ]; then STATUS=TIMEOUT
elif [ ! -f "$OUT/run.log" ]; then STATUS=ERROR
elif [ -z "$DONE_LINE" ] && [ "$ERRORS" -eq 0 ]; then STATUS=ERROR      # 没跑完也没报错 ⇒ 环境故障
elif [ "$ERRORS" -gt 0 ]; then STATUS=FAIL
else STATUS=OK
fi

# ---- 7) 报告 ----------------------------------------------------------------
REPORT="$OUT/latest.report"
{
  echo "# dc_parse_check — DC analyze-only 语法门"
  echo "ts=$(date -Iseconds)"
  echo "host=$HOST queue=$QUEUE module=$MODULE backend=stock"
  echo "remote_root=$RABS job=${jid:-none}"
  echo "filelist=$FILELIST files=$NFILES defines=[$DEFINES]"
  echo "elapsed_s=$ELAPSED timeout_s=$TIMEOUT dc_rc=${RC_LINE#RC=}"
  echo "status=$STATUS"
  echo "errors=$ERRORS"
  echo "ver_errors=$NVER"
  echo "other_errors=$NOTH"
  echo "analyze_tcl_failures=$NFAIL"
  echo "truncated_files=$TRUNC"
  echo "interrupted=$(sed -n '/^PARSE-INTERRUPTED/p' "$OUT/run.log" 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$TIMEOUT_HIT" = 1 ]; then
    echo "note=TIMEOUT: dc_shell 被 bkill（>${TIMEOUT}s）；下面的 error 行来自**不完整日志**，不当作判据"
  elif [ "$STATUS" = ERROR ]; then
    echo "note=ERROR: 日志里既没有 PARSE-DONE 也没有 Error 行 ⇒ 环境/提交故障，先看 lsf.err 与 run.log 尾部"
  fi
  echo "## first 20 VER- error lines (dedup, log order)"
  if [ -s "$T/ver.txt" ]; then sed 's/^[[:space:]]*//' "$T/ver.txt"; else echo "(none)"; fi
  if [ -s "$T/other.txt" ]; then
    echo "## other Error: lines without VER- code (first 5)"
    sed 's/^[[:space:]]*//' "$T/other.txt"
  fi
  if [ -s "$T/tclfail.txt" ]; then
    echo "## ANALYZE-FAIL (tcl-level, first 5)"
    sed 's/^[[:space:]]*//' "$T/tclfail.txt"
  fi
} > "$REPORT"

printf '\n[dc_parse] %s  errors=%s (VER=%s other=%s tcl=%s)  files=%s  elapsed=%ss\n' \
  "$STATUS" "$ERRORS" "$NVER" "$NOTH" "$NFAIL" "$NFILES" "$ELAPSED"
printf '[dc_parse] report: %s\n' "$REPORT"
if [ "$ERRORS" -gt 0 ] || [ "$NFAIL" -gt 0 ]; then
  sed 's/^[[:space:]]*/    /' "$T/ver.txt"
  sed 's/^[[:space:]]*/    /' "$T/other.txt"
  sed 's/^[[:space:]]*/    /' "$T/tclfail.txt"
fi

case "$STATUS" in
  OK) exit 0 ;;
  *)  exit 1 ;;
esac
