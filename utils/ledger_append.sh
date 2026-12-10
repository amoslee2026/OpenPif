#!/usr/bin/env bash
# ledger_append.sh — 台账行**追加**的唯一入口（并发安全，避免整文件重写互相覆盖）。
#
# 用法:
#   bash utils/ledger_append.sh plan/ongoing/ledger_review.tsv "I-642<TAB>major<TAB>..." [file2 "row2" ...]
#
# 规则（2026-12-03 起）：
#  1. 只允许追加，禁止把整表读进内存再写回（曾发生 I-213 行被并发覆盖丢失）。
#  2. 追加前在锁内检查首列 id 唯一；已存在 ⇒ 拒绝（rc=3），需人工改成新号或更新原行（更新走单独工具）。
#  3. 锁文件：temp/locks/<basename>.lock（不入库；不再写在台账目录）。
#  4. 追加后打印 `rg '^<id>\t'` 命中数，必须为 1。
set -uo pipefail
# 注意：row 参数**不要用 `printf '...%...'` 构造**——`%` 会被 printf 当格式符，导致行被截断
#      （2026-12-03 E-SHP-freeze 事故）。用 `row=$'...'` 变量或 here-string 传入。

# --check <tsv>：只校验行宽（每行 ≥5 列），不追加；CI/收尾用。
if [ "${1:-}" = "--check" ]; then
  f=${2:?usage: $0 --check <tsv>}
  bad=$(awk -F'	' 'NF<5 || NF>9 {print NR": NF="NF}' "$f" | head -20)
  if [ -n "$bad" ]; then echo "MALFORMED rows (need 5..9 cols):" >&2; echo "$bad" >&2; exit 1; fi
  echo "ledger rows ok: $f ($(wc -l < "$f") lines)"; exit 0
fi
[ $# -ge 2 ] || { echo "usage: $0 <tsv> \"<row>\" [<tsv> \"<row>\" ...]" >&2; exit 2; }
rc=0
while [ $# -ge 2 ]; do
  f=$1; row=$2; shift 2
  id=${row%%$'\t'*}
  if [ "$id" = "$row" ]; then echo "ERR: row must contain TAB and start with id: $row" >&2; rc=2; continue; fi
  mkdir -p temp/locks
  lock="temp/locks/$(basename "$f").lock"
  flock "$lock" -c "
    if grep -q \"^\$(printf '%s' '$id')\\t\" '$f'; then echo \"EXISTS: $id\" >&2; exit 3; fi
    printf '%s\\n' '$row' >> '$f'
  " || { rc=$?; continue; }
  n=$(grep -c "^$id"$'\t' "$f" || true)
  echo "appended $id (hits=$n)"
  [ "$n" = 1 ] || rc=4
done
exit $rc
