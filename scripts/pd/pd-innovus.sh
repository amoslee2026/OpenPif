#!/usr/bin/env bash
# =============================================================================
# pd-innovus.sh — 在 远端节点 上跑 offline offline Innovus（本仓缺省后端）
#
#   usage:
#     bash scripts/pd/pd-innovus.sh --version
#     bash scripts/pd/pd-innovus.sh -C ~/Thead/designs/openpif -- -no_gui -files flow.tcl
#     bash scripts/pd/pd-innovus.sh --backend module --version      # 回退站点 module
#
#   缺省后端 = $EDA_TOOLS/innovas/run_innovus_offline.sh（自包含 offline 25.12，
#   自带 license/env 装配，不需要 module load）。--backend module 走 pd-env.sh 的
#   stock Innovus（INVS_MODULE，缺省 innovus/25.12）。
#   cwd 语义：远端工作目录即 innovus 进程 cwd（INNOVUS_KEEP_CWD=1），Tcl 相对路径照常解析；
#   不设 -C 时用远端 $HOME。
# @spec-ref .omp/skills/syn2pr-invs/scripts/invs_backend.sh
# =============================================================================
set -uo pipefail

# EDA 工具路径 / module 名单一来源：仓根 config/eda_tools.sh
# shellcheck disable=SC1091
source "${EDA_TOOLS_CONF:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../config/eda_tools.sh}" \
    || { echo "pd-innovus: 缺 config/eda_tools.sh（或 EDA_TOOLS_CONF）" >&2; exit 1; }

HOST=${PD_HOST:-${EDA_NODE:-远端节点}}
BACKEND=${INVS_BACKEND:-$EDA_INVS_BACKEND}
LAUNCHER=${INVS_LAUNCHER:-}
WORKDIR=''
ARGS=()

while (($#)); do
    case $1 in
        -C)        WORKDIR=$2; shift 2 ;;
        -H|--host) HOST=$2; shift 2 ;;
        --backend) BACKEND=$2; shift 2 ;;
        --launcher) LAUNCHER=$2; shift 2 ;;
        --version) ARGS+=(-version); shift ;;
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        --)        shift; ARGS+=("$@"); break ;;
        *)         ARGS+=("$1"); shift ;;
    esac
done

if [[ $WORKDIR == "~/"* ]]; then
    rhome=$(ssh -o BatchMode=yes "$HOST" 'printf %s "$HOME"') || exit 90
    WORKDIR="$rhome/${WORKDIR#"~/"}"
fi

case $BACKEND in
    offline) : ;;
    module)  : ;;
    *) echo "pd-innovus: unknown backend $BACKEND (offline|module)" >&2; exit 2 ;;
esac

{
    if [[ $BACKEND == offline ]]; then
        if [[ -n $LAUNCHER ]]; then
            printf 'L=%q\n' "$LAUNCHER"
        else
            printf 'L=$HOME/%s\n' "$EDA_INVS_LAUNCHER_REL"
        fi
        printf '[ -f "$L" ] || { echo "pd-innovus: launcher missing: $L" >&2; exit 92; }\n'
        printf 'export INNOVUS_KEEP_CWD=1\n'
    else
        printf 'source %s >/dev/null 2>&1 || exit 93\n' "$EDA_REMOTE_ENV_SH"
        printf 'module unload %s >/dev/null 2>&1 || true\n' "${EDA_INVS_MODULE%%/*}"
        printf 'module load "${INVS_MODULE:-%s}" || exit 94\n' "$EDA_INVS_MODULE"
    fi
    if [[ -n $WORKDIR ]]; then
        printf 'cd %q || { echo "workdir missing: %s" >&2; exit 91; }\n' "$WORKDIR" "$WORKDIR"
    fi
    if [[ $BACKEND == offline ]]; then
        printf 'ksh "$L"%s\n' "$(printf ' %q' "${ARGS[@]}")"
    else
        printf '%s%s\n' "$EDA_INVS_BIN" "$(printf ' %q' "${ARGS[@]}")"
    fi
} | ssh -o BatchMode=yes -o ServerAliveInterval=30 "$HOST" bash -s
rc=$?
((rc == 0)) || printf 'pd-innovus: remote exit=%s\n' "$rc" >&2
exit "$rc"
