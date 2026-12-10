#!/usr/bin/env bash
# loop_check.sh — RTL 层组合环（SCC）机检：Verilator UNOPTFLAT + 完整环路径
#
# 为什么需要它
#   `bash utils/rtl_lint.sh` 判的是「0 error」，**不判组合环**：本仓 2026-11 之前在
#   `rtl/issue/openpif_issue_top.sv` 的 `wake_early` 上挂着一条
#   `/* verilator lint_off UNOPTFLAT */`（豁免理由是「待 DC link 复核」），于是
#   全树 `-Wall` 只报 12 warning / 0 UNOPTFLAT，而 DC 全核综合报
#   `(OPT-150) Timing loop detected` ×2 + `(OPT-314) Disabling timing arc` ×372
#   （I-203）：环是**真**的，只是被豁免注释吞掉了。
#   本脚本把「豁免注释剥掉」再 lint，因此 0 豁免 ≠ 无环：判据是**结构**，不是注释。
#
# 用法
#   bash utils/loop_check.sh [--out DIR] [--keep] [--as-is]
#     --out DIR   报告目录（默认按 utils/wbs_log.py 解析：logs/loop/latest/，
#                 子代理设 WBS_LOG_SCOPE/WBS_LOG_ID 时落 logs/loop/<scope>/）
#     --keep      保留临时树（默认删除），排查用
#     --as-is     不剥 UNOPTFLAT 豁免（= 现状视图；用于证明「豁免把环藏起来了」）
#
# 退出码
#   0 = 0 条组合环；1 = 有环（打印每条环的根信号 + 完整环路径）；2 = 环境/工具/例化失败
#
# 产物（默认路径）
#   logs/loop/latest/loop-<id>.log    verilator 原始输出
#   logs/loop/latest/report-<id>.md   机器可读摘要 + 每条环的路径
#
# 口径说明
#   * 计数单位是 **UNOPTFLAT 条目**（= Verilator 找到的 SCC 数，与 DC `(OPT-150)`
#     同为「环的个数」，不是被断掉的 arc 数）；每条的 `Example path` 就是信号级环路径。
#   * 环里含 RDLAT=0 的阵列读（`openpif_sram_model`）时，`SRAM_VIEW=blackbox` 的 DC
#     视图会因黑盒无 addr→data 弧而「消失」；本脚本用 RTL 视图，黑盒视图不参与判读。
set -u
cd "$(dirname "$0")/.."
ROOT=$(pwd)

OUT_ARG=""
KEEP=0
AS_IS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_ARG=${2:-}; shift 2 ;;
    --keep) KEEP=1; shift ;;
    --as-is) AS_IS=1; shift ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

command -v verilator >/dev/null || { echo "verilator missing" >&2; exit 2; }

if [ -n "$OUT_ARG" ]; then
  OUT=$OUT_ARG
  SINGLE=1
else
  OUT=$(python3 utils/wbs_log.py dir loop) || exit 2
  SINGLE=0
fi
mkdir -p "$OUT"
if [ "$SINGLE" = 1 ]; then
  LOG="$OUT/loop.log"; REP="$OUT/report.md"
else
  LOG=$(python3 utils/wbs_log.py file loop loop --ext .log) || exit 2
  REP=$(python3 utils/wbs_log.py file loop report --ext .md) || exit 2
  mkdir -p "$(dirname "$LOG")" "$(dirname "$REP")"
fi

# ---- 文件序与 rtl_lint.sh 一致：common 包 → 各 block 的 pkg/ → 其余源码 ------
shopt -s globstar nullglob
ordered=(rtl/**/*_pkg.sv rtl/*/pkg/*.sv rtl/**/*.sv)
mapfile -t FILES < <(printf '%s\n' "${ordered[@]}" | awk 'NF && !seen[$0]++')
[ "${#FILES[@]}" -eq 0 ] && { echo "no rtl files" >&2; exit 2; }

TOP=openpif_core_top
[ -f rtl/core/openpif_core_top.sv ] || { echo "missing $TOP" >&2; exit 2; }

# ---- 剥豁免：只改「含 UNOPTFLAT 豁免」的文件，其余原样（全树 cp -a，~5 MB）---
WAIVED=$(grep -rlE 'verilator lint_off UNOPTFLAT' rtl || true)
WORK=""
if [ "$AS_IS" = 0 ] && [ -n "$WAIVED" ]; then
  # 临时树必须落在同一文件系统（跨设备时 cp -al 不可用），故建在仓根下的隐藏目录
  WORK=$(mktemp -d -p . .loopchk.XXXXXX)
  trap '[ "$KEEP" = 1 ] || rm -rf "$WORK"' EXIT
  cp -a rtl "$WORK/rtl"
  for f in $WAIVED; do
    # 先写临时名再 mv：绝不复用原 inode（避免任何硬链接场景下写穿源文件）
    grep -vE 'verilator lint_(off|on) UNOPTFLAT' "$f" > "$WORK/strip.tmp"
    mv "$WORK/strip.tmp" "$WORK/$f"
  done
  # 重建文件清单指向临时树
  ordered=("$WORK"/rtl/**/*_pkg.sv "$WORK"/rtl/*/pkg/*.sv "$WORK"/rtl/**/*.sv)
  mapfile -t FILES < <(printf '%s\n' "${ordered[@]}" | awk 'NF && !seen[$0]++')
fi

# ---- 跑 Verilator：-Wall（含 UNOPTFLAT）+ --report-unoptflat（打完整环路径）--
#   -Wno-fatal：告警不变成 exit!=0（判据只认 UNOPTFLAT 条目数）
timeout 1800 verilator --lint-only -Wall -Wno-fatal -Wno-UNUSEDPARAM \
  --report-unoptflat --language 1800-2017 --top-module "$TOP" \
  "${FILES[@]}" >"$LOG" 2>&1
rc_v=$?
if [ "$rc_v" -ge 124 ]; then
  echo "verilator timeout/abort rc=$rc_v" >&2; exit 2
fi
ERRS=$(grep -cE '^%Error' "$LOG" || true)
ERRS=${ERRS:-0}
if [ "$ERRS" != 0 ]; then
  echo "verilator reported $ERRS %Error (see $LOG)" >&2
  exit 2
fi

LOOPS=$(grep -cE '^%Warning-UNOPTFLAT' "$LOG" || true)
LOOPS=${LOOPS:-0}
WARNS=$(grep -cE '^%Warning-' "$LOG" || true)
WARNS=${WARNS:-0}

# ---- 报告：每条环 = 根信号行 + 其后的 Example path 行 -----------------------
{
  echo "# 组合环机检（Verilator UNOPTFLAT / SCC）"
  echo
  echo "- 视图：$([ "$AS_IS" = 1 ] && echo 'as-is（保留 UNOPTFLAT 豁免）' || echo '剥离豁免（结构判据）')"
  echo "- top=$TOP files=${#FILES[@]} warnings=$WARNS"
  echo "- **loops=$LOOPS**（UNOPTFLAT 条目数；每条对应一个 SCC，含完整环路径）"
  echo "- 原始日志：\`$LOG\`"
  if [ -n "$WORK" ]; then
    echo "- 剥豁免的源文件：$(printf '%s ' $WAIVED)"
  fi
  echo
  if [ "$LOOPS" = 0 ]; then
    echo "结论：**0 条组合环**。"
  else
    echo "结论：**$LOOPS 条组合环**（改前非 0 / 改后必须为 0）。"
    echo
    awk '
      /^%Warning-UNOPTFLAT/ { inb=1; n++; print "## 环 " n""; print ""; print "```" ; print; next }
      inb && /Example path:/ { print; next }
      inb && /Widest variables|Suggest add|dot -Tpdf/ { inb=0; print "```"; print "" }
      inb && /^\s/ { print; next }
      inb { inb=0; print "```"; print "" }
    ' "$LOG"
  fi
} >"$REP"

echo "loops=$LOOPS warnings=$WARNS files=${#FILES[@]} report=$REP"
[ "$LOOPS" = 0 ] || exit 1
exit 0
