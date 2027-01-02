#!/usr/bin/env bash
# m2_issue 判据复核 —— 从 VCS 日志的 `[M1W]` 快照里取**最后一条**（cumulative，
# 最后一行即全程结论），断言 4 发射口径的两个宽度计数达到阈值。
#
# 用法：
#   ./check_issue_w.sh [sim.log]
#   缺省 sim.log = logs/sim/vcs/m2_issue/sim.log（utils/rtl_sim_vcs*.sh 的落盘位置）
#   MIN_MULTI_EX / MIN_RET_MAX 可覆盖阈值（缺省见 m2_issue.S 头注 / README §判据）
#
# 判据（spec/design/missue_4wide.md §7 + pkg RETIRE_W/RETIRE_MAX）：
#   multi_ex >= 32（同拍 ≥2 槽真在执行）且 ret_max >= 2（退休窗实测 ≥2 宽）
#
# 注：本脚本只复核**宽度判据**；用例是否 PASS 还要看 harness 的
#   `RESULT <case> PASS` 与 `signature: MATCH`（utils/lib_vcs_sig.sh）。
set -uo pipefail

min_me="${MIN_MULTI_EX:-32}"
min_rm="${MIN_RET_MAX:-2}"
log="${1:-logs/sim/vcs/m2_issue/sim.log}"

if [[ ! -f "$log" ]]; then
    echo "error: 找不到日志 $log（先跑 utils/rtl_sim_vcs_batch.sh --cases m2_issue）" >&2
    exit 2
fi

awk -v min_me="$min_me" -v min_rm="$min_rm" '
    /^\[M1W\] / {
        n = 0
        for (i = 1; i <= NF; i++) { n = split($i, kv, "="); if (n == 2) v[kv[1]] = kv[2] }
        have = 1
    }
    END {
        if (!have) { print "[m2_issue] FAIL 日志里没有 [M1W] 快照行（探针未编入？）"; exit 3 }
        me = v["multi_ex"] + 0; rm = v["ret_max"] + 0
        printf "[m2_issue] cyc=%s multi_ex=%s (>=%s) ret_max=%s (>=%s) iss_max=%s dec_max=%s\n",
               v["cyc"], v["multi_ex"], min_me, v["ret_max"], min_rm, v["iss_max"], v["dec_max"]
        ok = (me >= min_me) && (rm >= min_rm)
        print ok ? "[m2_issue] PASS 宽度判据成立" : "[m2_issue] FAIL 宽度判据不成立（计数恒 0 = 没有真实多发射）"
        exit ok ? 0 : 1
    }' "$log"
