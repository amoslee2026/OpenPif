#!/usr/bin/env bash
# 根 checkout 切到 main（需用户在自己终端执行；harness 策略禁止 agent 在共享 checkout 上 switch/stash）
set -eu
cd ${OPENPIF_HOME:-$(cd "$(dirname "$0")/.." && pwd)}
echo "== before =="; git log -1 --format='%h %s'; git status --porcelain | wc -l
git stash push -u -m "root pre-switch 2026-11-30"
git switch main
# agent 的工作分支是 mainline；main 未被 checkout 时由 agent 用 `git branch -f` 快进，
# 一旦根切到 main（main 被 checkout），branch -f 会被拒 ⇒ 这里用 ff-only 把 mainline 的提交拉进来。
git merge --ff-only mainline || { echo "WARN: main 无法 fast-forward 到 mainline（可能已分叉），请手动检查" >&2; }
echo "== after =="; git log -1 --format='%h %s'; git status --porcelain | wc -l
bash utils/whereami.sh || true
