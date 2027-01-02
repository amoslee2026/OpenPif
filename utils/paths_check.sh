#!/usr/bin/env bash
# paths_check.sh — 硬编码绝对路径检查（约定：路径统一由 utils/paths.sh 提供）
#
# 规则：shell / python 脚本 MUST NOT 写死 /home/<user>、/tmp/<dir> 之类绝对路径；
# 需要外部目录时从 utils/paths.sh 的 QY_* 变量取（可环境变量覆盖）。
# 允许：`${TMPDIR:-/tmp}`（标准环境变量兜底）；注释与文档不受检。
#
# 用法: bash utils/paths_check.sh [dir...]     # 默认 utils verification testbenchs model tests config
# 退出码：0 = 无命中；1 = 有命中（打印 file:line:内容）
set -uo pipefail
cd "$(dirname "$0")/.."

dirs=("$@")
[ ${#dirs[@]} -gt 0 ] || dirs=(utils verification testbenchs model tests config)

hits=$(grep -rnE --include='*.sh' --include='*.bash' --include='*.py' \
         -e '/home/[A-Za-z0-9_]' -e '/tmp/[A-Za-z0-9_]' "${dirs[@]}" 2>/dev/null \
       | grep -v '^utils/paths.sh:' \
       | grep -vE ':[0-9]+:[[:space:]]*#' \
       | grep -vF 'TMPDIR:-/tmp}' || true)

if [ -n "$hits" ]; then
  printf '%s\n' "$hits"
  echo "PATHS-HARDCODED hits=$(printf '%s\n' "$hits" | wc -l) — 改用 utils/paths.sh 的 QY_* 变量" >&2
  exit 1
fi
echo "PATHS-OK dirs=${dirs[*]}"
exit 0
