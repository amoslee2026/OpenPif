#!/usr/bin/env bash
# dc_jobs.sh — 同账号 LSF 作业的“提交者归属”查询/安全清理
# 背景：远端节点 所有作业都用 ${EDA_USER} 提交，owner 无法区分 subagent；bkill 易误杀
#       （2026-11-25 全核 ultra 473929 在 Mapping Optimizations 跑了 1h42m 被杀）。
# 归属两层：① 作业名 openpif_<AGENT_TAG>_<label>（第一屏可见，主判据）；
#           ② 登记表 logs/synth/dc_jobs.tsv（jobid -> agent/run_tag/stage/cwd/time）。
# 用法：list | who <jobid> | kill-mine <AGENT_TAG> [jobid...] | stale
set -uo pipefail
HOST=${DC_HOST:-${EDA_NODE:-远端节点}}
REG=${DC_JOB_REGISTRY:-logs/synth/dc_jobs.tsv}
cmd=${1:-list}
sshq(){ ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; $*"; }
case "$cmd" in
  list)
    echo "== 登记表（$REG）"; [ -f "$REG" ] && tail -20 "$REG" || echo "(空)"
    echo; echo "== LSF 现状"; sshq 'bjobs -o "jobid job_name stat exec_host submit_time" 2>/dev/null' || true ;;
  who)
    jid=${2:?usage: who <jobid>}
    echo "== registry"; [ -f "$REG" ] && awk -F'\t' -v j="$jid" '$1==j' "$REG" || true
    echo "== LSF"; sshq "bjobs -l $jid 2>/dev/null | head -20" || true ;;
  kill-mine)
    tag=${2:?usage: kill-mine <AGENT_TAG> [jobid...]}; shift 2 || true
    ids=("$@")
    if [ ${#ids[@]} -eq 0 ]; then
      live=$(sshq 'bjobs -noheader -o "jobid" 2>/dev/null' | tr -d ' ')
      mapfile -t ids < <(awk -F'\t' -v t="$tag" '$2==t{print $1}' "$REG" 2>/dev/null | while read -r j; do echo "$live" | grep -qx "$j" && echo "$j"; done)
    fi
    [ ${#ids[@]} -eq 0 ] && { echo "没有属于 $tag 的在飞作业"; exit 0; }
    for j in "${ids[@]}"; do
      own=$(awk -F'\t' -v j="$j" '$1==j{print $2}' "$REG" 2>/dev/null)
      [ "$own" = "$tag" ] || { echo "SKIP $j（owner=${own:-未知}）"; continue; }
      echo "kill $j (owner=$tag)"; sshq "bkill $j" >/dev/null 2>&1
    done ;;
  stale)
    [ -f "$REG" ] || { echo "(no registry)"; exit 0; }
    live=$(sshq 'bjobs -noheader -o "jobid" 2>/dev/null' | tr -d ' ')
    while IFS=$'\t' read -r jid agent rt stage cwd ts; do
      echo "$live" | grep -qx "$jid" || echo "ENDED $jid $agent $rt $stage ($ts)"
    done < "$REG" ;;
  *) echo "usage: $0 {list|who <jobid>|kill-mine <AGENT_TAG> [jobid...]|stale}"; exit 2 ;;
esac
