#!/usr/bin/env bash
# whereami.sh —— 取证前自检：我在哪个 worktree / 哪个 commit / 哪份 RTL。
# 用途：根治「在仓库根（他人的陈旧 checkout）里跑取证」这类错误。
# 用法：bash utils/whereami.sh      （退出码 0 = 可取证；1 = 身处共享根，禁止取证）
set -uo pipefail
SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(git -C "$(dirname "$SRC")/.." rev-parse --show-toplevel 2>/dev/null) || {
  echo "whereami: 不在 git 仓库内" >&2; exit 2; }
BR=$(git -C "$ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null)
HEAD=$(git -C "$ROOT" log -1 --format='%h %s' 2>/dev/null)
FP=$(cd "$ROOT" && bash utils/rtl_fingerprint.sh 2>/dev/null | head -1)
DIRTY=$(git -C "$ROOT" status --porcelain 2>/dev/null | wc -l)

echo "toplevel : $ROOT"
echo "branch   : $BR"
echo "head     : $HEAD"
echo "rtl_fp   : ${FP:-<unavailable>}"
echo "dirty    : $DIRTY paths"

case "$ROOT" in
  ${OPENPIF_HOME:-$(cd "$(dirname "$SRC")/.." && pwd)})
    if [ "$BR" = "main" ]; then
      echo "VERDICT  : ok（共享根已切到 main，canonical 位置）"
      exit 0
    fi
    echo "VERDICT  : 共享根仍停在 '$BR'（非 main）——禁止在此取证；请 cwd=wt/main-doc 或先跑 utils/root_switch_to_main.sh" >&2
    exit 1 ;;
esac
echo "VERDICT  : ok（worktree：$ROOT）"
exit 0
