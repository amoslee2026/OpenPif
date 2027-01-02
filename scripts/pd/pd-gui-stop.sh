#!/usr/bin/env bash
# =============================================================================
# pd-gui-stop.sh — 停止由 pd-gui.sh 启动的远端 GUI
#
#   usage:
#     bash scripts/pd/pd-gui-stop.sh --rundir /tmp/babelpro-pd/gui/innovus-2026...
#     bash scripts/pd/pd-gui-stop.sh --tool innovus --remote-kill   # 找不到 rundir 时按进程名收
#
#   原理：X11 通道就是那条 ssh；先 TERM 它，远端 X client 收到 IO error 会自行退出。
#   --remote-kill 额外向远端进程发 SIGTERM（窗口已关但进程残留时用）。
# =============================================================================
set -uo pipefail

HOST=${PD_HOST:-${EDA_NODE:-远端节点}}
RUNDIR=''
TOOL=innovus
REMOTE_KILL=0
WM_CLASS=''

while (($#)); do
    case $1 in
        --rundir)      RUNDIR=$2; shift 2 ;;
        --tool)        TOOL=$2; shift 2 ;;
        --remote-kill) REMOTE_KILL=1; shift ;;
        --wm-class)    WM_CLASS=$2; shift 2 ;;
        -H|--host)     HOST=$2; shift 2 ;;
        -h|--help)     sed -n '2,13p' "$0"; exit 0 ;;
        *)             echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

HERE=$(cd "$(dirname "$0")" && pwd)
say() { printf '  [%s] %s\n' "$1" "$2"; }

if [[ -n $RUNDIR ]]; then
    unit_f=$(sed -n '1p' "$RUNDIR/unit" 2>/dev/null || true)
    if [[ -n $unit_f ]] && systemctl --user is-active "$unit_f" >/dev/null 2>&1; then
        systemctl --user stop "$unit_f" 2>/dev/null || true
        say OK "已停止 systemd unit $unit_f"
    fi
    pid=$(cat "$RUNDIR/ssh.pid" 2>/dev/null || true)
    if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        for _ in 1 2 3 4 5; do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
        say OK "已 TERM keepalive ssh pid=$pid"
    else
        say '--' "rundir 里没有存活的 ssh pid（${RUNDIR}）"
    fi
fi

if ((REMOTE_KILL)); then
    out=$(bash "$HERE/pd-remote.sh" -H "$HOST" -c \
          "pkill -TERM -u \$USER -f 'bin/${TOOL} ' 2>/dev/null; pkill -TERM -u \$USER -x ${TOOL} 2>/dev/null; sleep 1; ps -u \$USER -o pid,cmd | grep -i -- '${TOOL}' | grep -v grep | head -3" 2>&1)
    if [[ -z $out ]]; then say OK "远端 ${TOOL} 进程已退出"; else say FAIL "远端仍有残留："; printf '%s\n' "$out" | sed 's/^/         /'; fi
fi

sleep 2
wm=${WM_CLASS:-$TOOL}
left=$(timeout 8 xwininfo -root -tree 2>/dev/null | grep -i -E "\(\"${wm}\" \"|Innovus|Tempus|Voltus|Genus" | grep -v 'Selection Owner' | head -2)
echo "------------------------------------------------------------"
if [[ -z $left ]]; then
    echo "RESULT: PASS  （本机已无该 GUI 窗口）"
    exit 0
fi
echo "RESULT: FAIL  （窗口仍在）"
printf '%s\n' "$left" | sed 's/^/         /'
exit 1
