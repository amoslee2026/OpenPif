#!/usr/bin/env bash
# =============================================================================
# pd-gui.sh — 在 远端节点 启动 EDA GUI，窗口经 X11 直显到本机（Win11 MobaXterm / Linux）
#
#   usage:
#     bash scripts/pd/pd-gui.sh                                     # innovus，cwd=~/Thead/temp
#     bash scripts/pd/pd-gui.sh --tool innovus --workdir ~/Thead/designs/openpif
#     bash scripts/pd/pd-gui.sh --tool tempus -- -gui
#
#   前提：本机 DISPLAY 可用（MobaXterm 已勾 X11-forwarding，或 Linux 桌面）；
#         本机到 远端节点（PD_HOST）免密 ssh 可用。
#   行为：本机起一条 keepalive ssh（setsid），远端 source pd-env.sh 后 exec 工具；
#         脚本轮询本机 X server 直到目标窗口出现才返回 0。ssh 进程即 X11 通道，
#         杀掉它窗口随之消失 —— 停用 pd-gui-stop.sh。
# =============================================================================
set -uo pipefail

# EDA 工具配置（REMOTE_ROOT / EDA_INVS_BIN 的唯一来源，见 AGENTS.md §7 第 10 条）
# shellcheck disable=SC1091
source "${EDA_TOOLS_CONF:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../config/eda_tools.sh}" \
    || { echo "$(basename "$0"): 缺 config/eda_tools.sh" >&2; exit 1; }

HOST=${PD_HOST:-${EDA_NODE:-远端节点}}
ENVSH=${PD_ENVSH:-}
[[ -n $ENVSH ]] || ENVSH="$EDA_REMOTE_ENV_SH"
RUNDIR_ROOT=${PD_GUI_RUNDIR:-/tmp/babelpro-pd/gui}
TOOL=innovus
WORKDIR="$REMOTE_ROOT/temp"
TIMEOUT=180
WM_CLASS=''
PRINT_REMOTE=0
EXTRA=()

while (($#)); do
    case $1 in
        --tool)     TOOL=$2; shift 2 ;;
        --workdir)  WORKDIR=$2; shift 2 ;;
        --timeout)  TIMEOUT=$2; shift 2 ;;
        --wm-class) WM_CLASS=$2; shift 2 ;;
        --print-remote) PRINT_REMOTE=1; shift ;;
        -H|--host)  HOST=$2; shift 2 ;;
        --)         shift; EXTRA=("$@"); break ;;
        -h|--help)  sed -n '2,18p' "$0"; exit 0 ;;
        *)          echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

die() { printf 'FAIL  %s\n' "$*" >&2; exit 1; }

# --- 1. 本机 X server 预检（--print-remote 只导脚本，不需要 X） --------------
if ((PRINT_REMOTE == 0)); then
    [[ -n ${DISPLAY:-} ]] || die "DISPLAY 未设置：MobaXterm 会话需勾选 X11-forwarding（或本地桌面登录）"
    xdpyinfo >/dev/null 2>&1 || die "DISPLAY=$DISPLAY 连不上 X server（MobaXterm 内置 X server 未运行？）"
    command -v xwininfo >/dev/null || die "缺 xwininfo（本机需 x11-utils）"
fi

# --- 2. 远端工具预检 ---------------------------------------------------------
remote_tool=$(bash "$(dirname "$0")/pd-remote.sh" -H "$HOST" -c "command -v -- $(printf '%q' "$TOOL")" 2>&1) \
    || die "远端 $TOOL 不可用：$remote_tool"
[[ -n $remote_tool ]] || die "远端 $TOOL 不在 PATH（pd-env.sh 未提供该工具？）"

# --- 3. 生成本次运行目录与远端脚本 -------------------------------------------
rundir="$RUNDIR_ROOT/$TOOL-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$rundir"
{
    printf 'if [ -r %s ]; then source %s >/dev/null 2>&1 || true; else echo "pd-env.sh not readable: %s" >&2; exit 90; fi\n' \
        "$ENVSH" "$ENVSH" "$ENVSH"
    printf '%s\n' 'echo "REMOTE_HOST=$(hostname 2>/dev/null) REMOTE_DISPLAY=$DISPLAY REMOTE_PWD=$PWD"'
    printf '_wd=%q\n' "$WORKDIR"
    printf '%s\n' 'case "$_wd" in "~/"*) _wd="$HOME/${_wd#"~/"}" ;; esac'
    printf '%s\n' 'test -p "$HOME/.pd-gui-in.fifo" || mkfifo "$HOME/.pd-gui-in.fifo"'
    printf '%s\n' 'setsid nohup tail -f /dev/null 2>/dev/null </dev/null >"$HOME/.pd-gui-in.fifo" &'
    printf 'exec env -C "$_wd" %q' "$TOOL"
    if ((${#EXTRA[@]})); then printf ' %q' "${EXTRA[@]}"; fi
    printf ' < "$HOME/.pd-gui-in.fifo"\n'
} >"$rundir/remote.sh"
printf 'host=%s tool=%s workdir=%s args=%s remote_bin=%s display=%s\n' \
    "$HOST" "$TOOL" "$WORKDIR" "${EXTRA[*]:-}" "$remote_tool" "$DISPLAY" >"$rundir/meta"

if ((PRINT_REMOTE)); then sed -n '1,$p' "$rundir/remote.sh"; exit 0; fi

# --- 4. 起 keepalive ssh（X11 通道） ------------------------------------------
# 关键：本机后台子进程会在调用方 shell 退出时被回收，X11 通道随之断、窗口消失。
# 因此默认交给 user systemd 常驻（unit 名落 rundir/unit），无 systemd 时才退回 setsid。
SSH_CMD="exec ssh -Y -o BatchMode=yes -o ForwardX11Trusted=yes -o ServerAliveInterval=30"
SSH_CMD+=" $(printf '%q' "$HOST") bash -s"
unit=''
if command -v systemd-run >/dev/null 2>&1 && systemctl --user is-system-running >/dev/null 2>&1; then
    unit="pd-gui-${TOOL}-$(date +%H%M%S)"
    if systemd-run --user --unit="$unit" --collect --quiet \
        --setenv=DISPLAY="${DISPLAY:-}" --setenv=XAUTHORITY="${XAUTHORITY:-$HOME/.Xauthority}" \
        bash -c "$SSH_CMD < $(printf '%q' "$rundir/remote.sh") >> $(printf '%q' "$rundir/launcher.log") 2>&1"; then
        printf '%s\n' "$unit" >"$rundir/unit"
    else
        unit=''
        printf 'WARN  systemd-run 启动失败，退回 setsid（窗口会随调用方 shell 退出而消失）\n' >&2
    fi
fi
if [[ -z $unit ]]; then
    setsid nohup ssh -Y -o BatchMode=yes -o ForwardX11Trusted=yes -o ServerAliveInterval=30 \
        "$HOST" bash -s >>"$rundir/launcher.log" 2>&1 <"$rundir/remote.sh" &
    ssh_pid=$!
    printf '%s\n' "$ssh_pid" >"$rundir/ssh.pid"
else
    ssh_pid=''
fi

launcher_alive() {
    if [[ -n $unit ]]; then
        systemctl --user is-active "$unit" >/dev/null 2>&1
    else
        kill -0 "${ssh_pid:-0}" 2>/dev/null
    fi
}

# --- 5. 等主窗口出现（先认标题，退而认 WM_CLASS + 尺寸） ----------------------
wm=${WM_CLASS:-$TOOL}
title_re='Implementation System|\(TM\) Implementation|"Tempus|"Voltus|"Genus|Design Compiler|IC Compiler'
deadline=$((SECONDS + TIMEOUT))
hit=''; weak=''
while ((SECONDS < deadline)); do
    tree=$(timeout 8 xwininfo -root -tree 2>/dev/null | grep -v 'Selection Owner')
    hit=$(printf '%s\n' "$tree" | grep -i -E "$title_re" | head -3)
    [[ -n $hit ]] && break
    # 兜底：工具类窗口且宽度 >= 600（排除 splash / icon 小窗）
    weak=$(printf '%s\n' "$tree" | awk -v wm="${wm}" '
        index($0, "(\"" wm "\" \"") { if (match($0, /[0-9]+x[0-9]+\+/)) {
            split(substr($0, RSTART, RLENGTH), d, "x"); if (d[1] + 0 >= 600) print } }' | head -3)
    [[ -n $weak ]] && break
    launcher_alive || break
    sleep 3
done

[[ -z $hit && -n $weak ]] && hit=$weak

if [[ -z $hit ]]; then
    if ! launcher_alive; then
        printf 'FAIL  启动进程已退出（窗口不会出现）；launcher.log：\n' >&2
    else
        printf 'FAIL  窗口未在 %ss 内出现；launcher.log 末尾：\n' "$TIMEOUT" >&2
    fi
    tail -n 15 "$rundir/launcher.log" >&2
    printf '      rundir=%s\n' "$rundir" >&2
    exit 1
fi

printf 'OK    窗口已显示在本机 DISPLAY=%s\n' "$DISPLAY"
printf '%s\n' "$hit" | sed 's/^/       /'
printf '      rundir=%s  unit=%s  ssh_pid=%s  remote=%s\n' "$rundir" "${unit:-<setsid>}" "${ssh_pid:-none}" "$remote_tool"
printf '      停止：bash %s/pd-gui-stop.sh --rundir %s\n' "$(cd "$(dirname "$0")" && pwd)" "$rundir"
printf 'RESULT: PASS\n'
