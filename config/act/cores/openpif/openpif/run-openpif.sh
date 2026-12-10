#!/bin/sh
# run-openpif.sh - ACT4 run command for the OPENPIF functional model.
#
# Usage (as referenced by run_cmd.txt):
#   run-openpif.sh --elf <elf>
#
# Prints the ACT4 summary line that run_tests.py parses:
#   RVCP-SUMMARY: TEST PASSED|FAILED - Test File "<elf>"
#
# The model writes JSON to stdout; a pass is tohost == 1 (the env's
# RVMODEL_HALT_PASS value).
set -u

# 路径统一配置（唯一出处）：本脚本有两种布局——
#   仓内    <repo>/config/act/cores/<core>/<core>/run-openpif.sh   （向上 5 层到仓根）
#   容器内  /work/config/cores/<core>/<core>/run-openpif.sh        （ACT_REPO 挂载在 /work，向上 4 层）
# 所以仓根取「最近的、含 utils/paths.sh 的祖先」，不写死任何绝对路径。
# 容器里若没有把仓挂进来就没有 utils/paths.sh，此时 ISS 默认值无意义，
# 必须用 ISS= 显式指向容器内的 ISS 可执行文件（ISS 显式覆盖始终优先）。
ROOT=$(cd "$(dirname "$0")" && pwd)
cand=$ROOT
while [ "$cand" != / ] && [ ! -f "$cand/utils/paths.sh" ]; do cand=$(dirname "$cand"); done
if [ -f "$cand/utils/paths.sh" ]; then
  ROOT=$cand
  . "$ROOT/utils/paths.sh"
else
  # 容器内无仓挂载：ACT_REPO 在 /work，脚本位于 config/cores/<core>/<core>/（向上 4 层）
  for _ in 1 2 3 4; do ROOT=$(dirname "$ROOT"); done
fi

ISS="${ISS:-$ROOT/logs/act/work/iss}"
if [ ! -x "$ISS" ]; then
  echo "run-openpif: ISS not executable: $ISS" >&2
  echo "  宿主：先跑 utils/act_run.sh 生成 ISS；容器：act_generate.sh 已挂 logs/act/work 到 /act-work 并注入 ISS=/act-work/iss" >&2
  exit 2
fi
elf=""
for a in "$@"; do
  case "$a" in
    --elf|-*) ;;
    *) elf="$a" ;;
  esac
done
if [ -z "$elf" ]; then
  echo "usage: $0 --elf <elf>" >&2
  exit 2
fi

json=$("$ISS" --elf "$elf" 2>/dev/null | tail -1)
case "$json" in
  *'"tohost_pass":true'*)
    echo "RVCP-SUMMARY: TEST PASSED - Test File \"$elf\""
    exit 0
    ;;
esac
echo "RVCP-SUMMARY: TEST FAILED - Test File \"$elf\""
echo "$json" >&2
exit 1
