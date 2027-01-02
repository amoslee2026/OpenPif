#!/usr/bin/env bash
# vcs_warncheck.sh — VCS 日志告警分诊入口（判据见 utils/vcs_warncheck.py 头注释）。
#
# 背景（I-129，2026-11-24）：`rc=0` 只代表没有 `Error-`，**不覆盖高危 `Warning-`**。
# 当天 VCS 把 `csr_mxstatus` 按 1 bit 隐式网处理（IPDW/INAV/PCWM-W 三条告警、rc=0），
# `MX.MM` 取 X ⇒ `hello_world`/`plic_int` 5 万拍 idle。本脚本把这类告警逐条挑出来。
#
# 用法:
#   bash utils/vcs_warncheck.sh                     # 默认读 logs/vcs_compile/latest/compile.log
#                                                   #（再退到 logs/vendor_tb/vcs/latest/compile.log）
#   bash utils/vcs_warncheck.sh <compile.log> ...   # 指定日志（可多个 / 也可喂 sim.log）
#   bash utils/vcs_warncheck.sh --strict            # suspicious 也判失败
#   bash utils/vcs_warncheck.sh --out F --strict    # 报告落 F（默认 logs/vcs_warncheck/latest/warncheck.md）
#   bash utils/vcs_warncheck.sh --self-test         # 用内置合成日志自检（不连集群）
#
# 退出码: 0 = 无非放行 fatal（--strict 时还要求无非放行 suspicious）；1 = 有；2 = 找不到输入
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
. utils/paths.sh

LOGS=()
OUT=${WARNCHECK_OUT:-logs/vcs_warncheck/latest/warncheck.md}
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --out)       OUT=$2; shift 2 ;;
        --allow)     ARGS+=(--allow "$2"); shift 2 ;;
        --log)       ARGS+=(--log "$2"); shift 2 ;;
        --max-items) ARGS+=(--max-items "$2"); shift 2 ;;
        --strict|--self-test) ARGS+=("$1"); shift ;;
        -h|--help)   sed -n '2,24p' "$0"; exit 0 ;;
        -*)          echo "[warncheck] 未知参数: $1" >&2; exit 2 ;;
        *)           LOGS+=("$1"); shift ;;
    esac
done

for f in "${LOGS[@]:-}"; do
    [ -n "$f" ] && ARGS+=(--log "$f")
done

# --self-test 自己造临时目录，忽略 --out
case " ${ARGS[*]-} " in
    *" --self-test "*) exec python3 utils/vcs_warncheck.py "${ARGS[@]}" ;;
esac

if [ "$OUT" = "-" ]; then
    ARGS+=(--out -)
else
    ARGS+=(--out "$OUT")
fi

exec python3 utils/vcs_warncheck.py "${ARGS[@]}"
