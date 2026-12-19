#!/usr/bin/env bash
# check_root_clean.sh -- 仓库根目录污染检测 / 可逆清理：误落到根的产物移动到 temp/deleted/root-cleanup-<YYYYMMDD>/
# 用法：bash utils/check_root_clean.sh [--check|--fix|--help]
# 退出码：--check 0=干净 / 1=有 offender / 2=不在 git 仓；--fix 0=清理完成（tracked 条目只报告不删）
set -uo pipefail

SRC=${BASH_SOURCE[0]:-$0}
MODE=check
BADARG=0
case "${1:-}" in
  ""|--check) MODE=check ;;
  --fix)      MODE=fix ;;
  -h|--help)  MODE=help ;;
  *)          echo "unknown argument: $1" >&2; MODE=help; BADARG=1 ;;
esac

usage() {
  cat <<'EOF'
用法: bash utils/check_root_clean.sh [--check|--fix|--help]

  --check  列出根目录下不符合约定的条目（默认），有则 rc=1
  --fix    把 offender 移动到 temp/deleted/root-cleanup-<YYYYMMDD>/，rc=0
           已被 git 跟踪的条目只打印 TRACKED (skip)，由人工处理 index
  --help   打印本帮助

根目录合法条目：
  1. `git ls-tree --name-only HEAD` 的顶层名字（已跟踪内容）
  2. 项目约定的本地目录：temp wt refs vendor_tb local traceability
  3. 隐藏基建：.git .omp .serena
其余任何文件/目录（含 dotfile）都判 offender。
EOF
}

if [ "$MODE" = help ]; then
  usage
  exit "$([ "$BADARG" -eq 1 ] && echo 2 || echo 0)"
fi

# 定位仓库根：优先 git，其次按脚本位置回退；不在 work tree 内直接 rc=2
ROOT=$(git rev-parse --show-toplevel 2>/dev/null || true)
if [ -z "$ROOT" ]; then
  ROOT=$(realpath -m "$(dirname "$SRC")/.." 2>/dev/null || true)
fi
[ -n "$ROOT" ] || { echo "cannot locate repo root" >&2; exit 2; }
cd "$ROOT" || { echo "cannot cd to $ROOT" >&2; exit 2; }
if [ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" != "true" ]; then
  echo "not a git work tree: $ROOT" >&2
  exit 2
fi

# 允许清单：HEAD 顶层 + 本地约定目录 + 隐藏基建
declare -A ALLOW=()
while IFS= read -r n; do
  [ -n "$n" ] && ALLOW["$n"]=1
done < <(git ls-tree --name-only HEAD 2>/dev/null || true)
for n in temp wt refs vendor_tb local traceability .git .omp .serena; do
  ALLOW["$n"]=1
done

# 枚举根目录条目（含 dotfile）
shopt -s dotglob nullglob
offenders=()
for p in *; do
  [ -n "${ALLOW[$p]:-}" ] && continue
  offenders+=("$p")
done

N=${#offenders[@]}
M=0
K=0
if [ "$MODE" = fix ]; then
  DEST="temp/deleted/root-cleanup-$(date +%Y%m%d)"
  mkdir -p "$DEST" || { echo "cannot create $DEST" >&2; exit 2; }
  for p in "${offenders[@]}"; do
    if git ls-files --error-unmatch -- "$p" >/dev/null 2>&1; then
      echo "TRACKED (skip): $p"
      K=$((K + 1))
      continue
    fi
    tgt="$DEST/$p"
    if [ -e "$tgt" ] || [ -L "$tgt" ]; then
      tgt="$DEST/$p.$(date +%H%M%S)"
    fi
    if mv -- "$p" "$tgt"; then
      echo "moved: $p -> $tgt"
      M=$((M + 1))
    else
      echo "move failed: $p" >&2
    fi
  done
else
  for p in "${offenders[@]}"; do
    echo "OFFENDER: $p"
  done
  if [ "$N" -gt 0 ]; then
    echo "remedy: bash utils/check_root_clean.sh --fix"
  fi
fi

echo "offenders=$N moved=$M tracked_skipped=$K"

if [ "$MODE" = check ] && [ "$N" -gt 0 ]; then
  exit 1
fi
exit 0
