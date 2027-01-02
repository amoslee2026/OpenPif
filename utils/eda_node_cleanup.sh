#!/usr/bin/env bash
# utils/eda_node_cleanup.sh —— 远端节点 远端 scratch 回收（强制 keep-list，默认 dry-run）
#
# 背景（2026-11-28 事故）：远端节点 `/home`（9.5 TB 共享池）写满
#   ⇒ 块级 DC 因 `checksum creation failed` 全废（`lsucb2`/487481）。当时一次
#   "按 mtime 最旧优先"的批量清盘**没有 keep-list**，误删
#   `jobs/vcst_openpif-pmp-smoke_20261112-123353` 与
#   `jobs/sg_openpif-pmp-smoke_20261112-123454`（`reports/experiments/lint/*.json`
#   的 remote_dir，本地 JSON 摘要现为唯一副本）。
#
# 用法：
#   bash utils/eda_node_cleanup.sh                       # dry-run：只打印候选与体积
#   bash utils/eda_node_cleanup.sh --apply               # 真移走（远端 mv → <TMP_ROOT>/eda_trash/）
#   MIN_AGE_DAYS=7 MAX_FREE_GB=300 bash utils/eda_node_cleanup.sh --apply
#
# 跳过规则（任一命中即不处理）：见 utils/eda_node_cleanup.py 文件头。
set -u
APPLY=0; [ "${1:-}" = "--apply" ] && APPLY=1
MIN_AGE_DAYS=${MIN_AGE_DAYS:-3}
MAX_FREE_GB=${MAX_FREE_GB:-200}
REMOTE=${EDA_NODE:-远端节点}
ROOT=${EDA_JOBS_ROOT:-Thead/${EDA_PROJ_DIR:?set EDA_PROJ_DIR}/jobs}
HERE=$(dirname "$0")

# 1) keep-list：本仓文件里以字面量引用过的 `jobs/<name>`
KEEP=./temp/node_keep_$(date +%s).txt
mkdir -p ./temp
# 注意：tb 生成物（verification/tb/**/build*，实测 226 GB）与 rg 一样不扫——原命令是 rg，
# 默认尊重 .gitignore；grep -r 不会，故显式排除（仓内无 build* 目录下的入库文件）。
grep -rhoE 'jobs/[A-Za-z0-9_.-]{6,}' --exclude-dir='build*' --exclude-dir='__pycache__' --exclude-dir='.git' reports plan spec docs utils verification 2>/dev/null \
  | sed 's|.*jobs/||; s/[.,)`"]*$//' | sort -u | grep -E . > "$KEEP" || true
N=$(grep -cE . "$KEEP" 2>/dev/null || true); N=${N:-0}
echo "[keep-list] $N entries → $KEEP"
if [ "$N" -lt 3 ]; then
  echo "[keep-list] 条目过少($N) ⇒ 拒绝执行（防退化成无 keep-list 的批量删）" >&2
  exit 2
fi

# 2) 在跑/刚结束的 LSF 作业名（一并跳过）
JOBS=$(ssh -o ConnectTimeout=20 "$REMOTE" \
  'source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -a -o job_name 2>/dev/null' \
  | tr -d ' ' | grep -E . | paste -sd' ' - || true)

# 3) 推执行体并运行
ssh -o ConnectTimeout=20 "$REMOTE" "cat > /tmp/.eda_node_cleanup.py" < "$HERE/eda_node_cleanup.py"
ssh -o ConnectTimeout=60 "$REMOTE" \
  "APPLY=$APPLY MIN_AGE_DAYS=$MIN_AGE_DAYS MAX_FREE_GB=$MAX_FREE_GB ROOT=$ROOT JOBS='$JOBS' python3 /tmp/.eda_node_cleanup.py" \
  < "$KEEP"
STATUS=$?
echo "[cleanup] rc=$STATUS (dry-run=0 只打印；--apply 才搬)"
exit $STATUS
