#!/usr/bin/env bash
# check.sh —— m4_cmo_ring 的双判据单例判定
#
# 判据（两条都必须成立）：
#   1) `RESULT m4_cmo_ring PASS <cycles>`（程序内自检位图全 0）
#   2) 日志里 `[l2][INCL_TO]` 的出现次数为 **0**
#      —— `openpif_l2` 在 `S_INCD` 等 `l2_inc_evict_ack` 超过 `INCL_TO`（256 拍）时
#         才打这条 $display；出现即说明 inclusive 反标出现了环（丢严格 inclusive）。
#      regress.sh 只判 RESULT + signature，覆盖不到这条 ⇒ 本脚本是它的补充。
#
# 用法：
#   ./check.sh                 # 默认 verilator 单例
#   ./check.sh --sim vcs       # 走 VCS 链路（utils/rtl_sim_vcs.sh）
#   ./check.sh --jobs 4
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m4_cmo_ring"
sim="verilator"
jobs=2

while [[ $# -gt 0 ]]; do
    case "$1" in
        --sim)  sim="${2:?--sim needs a value}"; shift ;;
        --jobs) jobs="${2:?--jobs needs a value}"; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

runner="$root/utils/rtl_sim.sh"
[[ "$sim" == "vcs" ]] && runner="$root/utils/rtl_sim_vcs.sh"

log=/tmp/${name}_check_$$.log
bash "$runner" --case "$name" --jobs "$jobs" >"$log" 2>&1
rrc=$?

res_line="$(grep -E '^RESULT ' "$log" | tail -1)"
# 两个 runner 的前缀不同：`utils/rtl_sim.sh` 打 `[sim] signature:`，
# `utils/rtl_sim_vcs.sh` 打 `[vcs] signature:`。此前只认 `[sim]` ⇒ `--sim vcs`
# 永远拿到 <none> 并判 FAIL（与 RESULT 已经 PASS 矛盾）。
sig_line="$(grep -E '^\[(sim|vcs)\] signature' "$log" | tail -1)"
incl_to="$(grep -c '\[l2\]\[INCL_TO\]' "$log")"

echo "runner   : $runner (rc=$rrc)"
echo "$res_line"
echo "signature: ${sig_line:-<none>}"
echo "INCL_TO  : $incl_to"

fail=0
[[ "$res_line" == *" PASS "* ]] || { echo "[check] FAIL: RESULT 行不是 PASS"; fail=1; }
[[ "$sig_line" == *"MATCH"* ]]  || { echo "[check] FAIL: signature 不是 MATCH"; fail=1; }
[[ "$incl_to" -eq 0 ]]          || { echo "[check] FAIL: [l2][INCL_TO] 计数 = $incl_to（期望 0）"; fail=1; }

if [[ $fail -eq 0 ]]; then
    echo "[check] PASS $name（RESULT PASS + signature MATCH + INCL_TO=0）"
    exit 0
fi
echo "[check] FAIL $name（完整日志：$log）"
echo "[check] 复现：bash $runner --case $name --jobs $jobs"
exit 1
