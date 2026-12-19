#!/usr/bin/env bash
# =============================================================================
# pd-remote.sh — 在 远端节点 的 PD 环境里执行命令（本机只做编排，EDA 一律远端跑）
#
#   usage:
#     bash scripts/pd/pd-remote.sh -c 'command -v innovus'
#     bash scripts/pd/pd-remote.sh -C ~/Thead/designs/openpif -c 'make -n pr'
#     bash scripts/pd/pd-remote.sh -C ~/Thead/temp <<'EOF'
#     bjobs -u $USER
#     EOF
#
#   远端脚本先 source pd-env.sh（module + 真 LSF + 许可），再 cd 到 -C 目录，再执行命令。
#   命令文本经 stdin 传入，不经过多层引号，可含单双引号。
# =============================================================================
set -uo pipefail

# EDA 工具配置（REMOTE_ROOT / EDA_INVS_BIN 的唯一来源，见 AGENTS.md §7 第 10 条）
# shellcheck disable=SC1091
source "${EDA_TOOLS_CONF:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../config/eda_tools.sh}" \
    || { echo "$(basename "$0"): 缺 config/eda_tools.sh" >&2; exit 1; }

HOST=${PD_HOST:-${EDA_NODE:-远端节点}}
ENVSH=${PD_ENVSH:-}
[[ -n $ENVSH ]] || ENVSH="$EDA_REMOTE_ENV_SH"
WORKDIR=''
CMD=''

while (($#)); do
    case $1 in
        -c)        CMD=$2; shift 2 ;;
        -C)        WORKDIR=$2; shift 2 ;;
        -H|--host) HOST=$2; shift 2 ;;
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        *)         echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

# 本地展开远端 HOME，避免 %q 把 ~ 转义成字面量
if [[ $WORKDIR == "~/"* ]]; then
    rhome=$(ssh -o BatchMode=yes "$HOST" 'printf %s "$HOME"')
    WORKDIR="$rhome/${WORKDIR#"~/"}"
fi

{
    printf 'if [ -r %s ]; then source %s >/dev/null 2>&1 || true; else echo "pd-env.sh not readable: %s" >&2; exit 90; fi\n' \
        "$ENVSH" "$ENVSH" "$ENVSH"
    if [[ -n $WORKDIR ]]; then
        printf 'cd %q || { echo "workdir missing: %s" >&2; exit 91; }\n' "$WORKDIR" "$WORKDIR"
    fi
    if [[ -n $CMD ]]; then
        printf '%s\n' "$CMD"
    else
        cat
    fi
} | ssh -o BatchMode=yes -o ServerAliveInterval=30 "$HOST" bash -s
rc=$?
((rc == 0)) || printf 'pd-remote: remote exit=%s\n' "$rc" >&2
exit "$rc"
