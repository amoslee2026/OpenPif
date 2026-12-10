#!/usr/bin/env bash
# check_fu_to_part.sh — 「FU → IQ 分区」只能有一个真源（I-173 的静态保护）
#
# 为什么需要它
#   分区归属同时被两处使用：
#     ① `rtl/issue/pkg/openpif_issue_pkg.sv` 的 `fu_to_part()`：IQ 用它决定
#        一个 uop 落哪个分区（从而占用该分区的槽）；
#     ② `rtl/rename/openpif_dispatch.sv` 的前缀仲裁：用它给各分区**记账**
#        （`int'(iq_free_i[..])` 是本拍该分区还能收几条）。
#   两份表一旦漂移，就会出现"记账按 A 分区、实际落 B 分区" ⇒ 某分区被超发。
#   实测（perf/issueperf，CoreMark i10）：`dispatch` 的本地拷贝缺 `FU_NOP`
#   （非法指令 / 取指异常 uop）⇒ 按 MEM（96 槽）记账、实际落 ALU（48 槽）；
#   取指异常 uop 成串派发时 ALU 分区超发，空槽不足的 lane 被写到默认槽 0，
#   覆盖最老活项（ROB head）⇒ 确定性死锁。
#
# 判据（任一不满足 ⇒ rc=1）
#   1) `rtl/rename/openpif_dispatch.sv` 里 `lane_part[...]` 的赋值必须来自
#      `openpif_issue_pkg::fu_to_part(`（同一真源）；
#   2) 该文件里不得再出现本地 `case (dec_uop_i[...].fu)` 形式的分区表拷贝；
#   3) 该文件 `import openpif_issue_pkg` 存在（否则真源不可见）。
#
# 用法: bash utils/check_fu_to_part.sh
# 退出码: 0 = 通过；1 = 发现第二份分区表；2 = 文件缺失/用法错误
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DISP="$ROOT/rtl/rename/openpif_dispatch.sv"
PKG="$ROOT/rtl/issue/pkg/openpif_issue_pkg.sv"

[ -f "$DISP" ] || { echo "missing: $DISP" >&2; exit 2; }
[ -f "$PKG" ]  || { echo "missing: $PKG" >&2; exit 2; }

rc=0

# 1) 真源必须被 import
if ! grep -qE '^\s*import\s+openpif_issue_pkg::\*;' "$DISP"; then
  echo "[fail] $DISP 未 import openpif_issue_pkg（fu_to_part 不可见）" >&2
  rc=1
fi

# 2) lane_part 的赋值必须走 fu_to_part
if ! grep -qE 'lane_part\[[^]]*\]\s*=\s*openpif_issue_pkg::fu_to_part\(' "$DISP"; then
  echo "[fail] $DISP 的 lane_part 未取自 openpif_issue_pkg::fu_to_part" >&2
  rc=1
fi

# 3) 不得出现本地 fu→part 的 case 拷贝（case (dec_uop_i[...].fu) / case (fu)）
if grep -nE 'case\s*\(\s*(dec_uop_i\[[^]]*\]\.)?fu\s*\)' "$DISP"; then
  echo "[fail] $DISP 出现本地 fu→分区 case 拷贝（必须改用 fu_to_part）" >&2
  rc=1
fi

# 4) fu_to_part 里 FU_NOP 必须仍归 ALU（IQ 侧契约；抽检防止被误改）
if ! grep -qE 'FU_ALU,\s*FU_NOP:\s*return\s+IQ_P_ALU;' "$PKG"; then
  echo "[warn] $PKG 的 fu_to_part 不再是 'FU_ALU, FU_NOP -> ALU'（请同步 review dispatch 记账）" >&2
fi

if [ "$rc" -eq 0 ]; then
  echo "check_fu_to_part: PASS（分区真源唯一）"
fi
exit "$rc"
