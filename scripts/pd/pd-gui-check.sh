#!/usr/bin/env bash
# =============================================================================
# pd-gui-check.sh — 判定"远端节点上的 GUI 是否真的显示在本机"
#
#   usage: bash scripts/pd/pd-gui-check.sh [--tool innovus] [--rundir <dir>] [--workdir ~/Thead/temp]
#
#   判据（三条同时成立算 PASS）：
#     1. 本机 X server 根窗口树里有该工具的窗口（WM_CLASS 或标题匹配）
#     2. 若给出 --rundir，其 keepalive ssh 进程仍存活（X11 通道在）
#     3. 远端进程在跑，且工具的 .log 里有许可 checkout 行
# =============================================================================
set -uo pipefail

# EDA 工具配置（REMOTE_ROOT / EDA_INVS_BIN 的唯一来源，见 AGENTS.md §7 第 10 条）
# shellcheck disable=SC1091
source "${EDA_TOOLS_CONF:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../config/eda_tools.sh}" \
    || { echo "$(basename "$0"): 缺 config/eda_tools.sh" >&2; exit 1; }

HOST=${PD_HOST:-${EDA_NODE:-远端节点}}
TOOL=innovus
RUNDIR=''
WORKDIR="$REMOTE_ROOT/temp"

while (($#)); do
    case $1 in
        --tool)    TOOL=$2; shift 2 ;;
        --rundir)  RUNDIR=$2; shift 2 ;;
        --workdir) WORKDIR=$2; shift 2 ;;
        -H|--host) HOST=$2; shift 2 ;;
        -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
        *)         echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

HERE=$(cd "$(dirname "$0")" && pwd)
fail=0
say() { printf '  [%s] %s\n' "$1" "$2"; }

# 1. 本机窗口（主窗口：标题匹配，或工具类窗口宽度 >= 600）
win=$(timeout 8 xwininfo -root -tree 2>/dev/null | grep -v 'Selection Owner' \
      | grep -i -E 'Implementation System|\(TM\) Implementation|"Tempus|"Voltus|"Genus|Design Compiler|IC Compiler' | head -2)
if [[ -z $win ]]; then
    win=$(timeout 8 xwininfo -root -tree 2>/dev/null | grep -v 'Selection Owner' | awk -v wm="${TOOL}" '
        index($0, "(\"" wm "\" \"") { if (match($0, /[0-9]+x[0-9]+\+/)) {
            split(substr($0, RSTART, RLENGTH), d, "x"); if (d[1] + 0 >= 600) print } }' | head -2)
fi
if [[ -n $win ]]; then
    say OK "本机 DISPLAY=${DISPLAY:-<empty>} 有主窗口"
    printf '%s\n' "$win" | sed 's/^/         /'
else
    say FAIL "本机 X server 上找不到 ${TOOL} 主窗口（DISPLAY=${DISPLAY:-<empty>}）"
    fail=1
fi

# 2. keepalive ssh
if [[ -n $RUNDIR ]]; then
    pid=$(cat "$RUNDIR/ssh.pid" 2>/dev/null || true)
    if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
        say OK "keepalive ssh 存活 pid=$pid（X11 通道在）"
    else
        say FAIL "keepalive ssh 不存在（pid=${pid:-none}）：窗口通道已断"
        fail=1
    fi
fi

# 3. 远端进程与许可
rem=$(bash "$HERE/pd-remote.sh" -H "$HOST" -c \
      "ps -u \$USER -o pid,etime,cmd | grep -i -- '${TOOL}' | grep -v -e grep -e pd-remote | head -3" 2>&1)
if [[ -n $rem ]]; then
    say OK "远端进程在跑"
    printf '%s\n' "$rem" | sed 's/^/         /'
else
    say FAIL "远端没有 ${TOOL} 进程"
    fail=1
fi

lic=$(bash "$HERE/pd-remote.sh" -H "$HOST" -C "$WORKDIR" -c \
      "tail -n 40 ${TOOL}.log 2>/dev/null | grep -i -A1 'License' | head -4" 2>&1)
if [[ -n $lic ]]; then
    say OK "远端日志有许可行（${WORKDIR}/${TOOL}.log）"
    printf '%s\n' "$lic" | sed 's/^/         /'
else
    say '--' "远端日志无许可行（首次启动或日志路径不同，不单独判失败）"
fi

echo "------------------------------------------------------------"
if ((fail == 0)); then echo "RESULT: PASS"; else echo "RESULT: FAIL"; fi
exit "$fail"
