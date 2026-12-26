#!/usr/bin/env bash
# dc_synth strict-scan + dc_qor TNS-sign regression self-test.
#
# Why (two coupled false-negatives/positives, GlueVal job 843750, 2026-12-20):
#  A) dc_synth.sh 失败门控的 run.log 严格扫描曾把 CMD-013 浮点解析副产物
#     （bu_top 末尾 area 属性查询 `Error: expected floating-point number but got ""`
#     + 续行 `Use error_info for more info. (CMD-013)`）单独判成 FAIL ⇒ 驱动 rc=4，
#     而同一份产物 publish_qor 已把它降为 benign（error_count=0/benign=1，valid=true）。
#     真实证据：logs/synth/ip_bottomup-SqCam24GlueVal driver.log
#       "[dc_synth] FAIL in top_link" … "[dc_synth] dc_qor.json: valid=True" … "stage link FAILED"。
#     修：扫描只豁免「Error: 行 + 下一行恰为 (CMD-013) 浮点解析」组合（与 publish_qor.sh
#     同一判级）；VER/ELAB/UID/LINK/ERROR-HIER/非零 RC 命中不受影响。
#  B) publish_qor.sh 之前直接吃 qor.rpt `Design` 汇总行的 TNS，而 V-2023.12 把这行打成
#     **无符号幅度**（`Design  WNS: 0.0517  TNS: 0.4519`，同行 WNS 也丢符号），使
#     dc_qor.json 落 +0.4519，与 report.sh / timing.rpt 的负号 TNS 口径冲突
#     （reported +0.4519 vs qor.rpt path-group -0.3453/-0.1066）。
#     修：有 per-path-group `Total Negative Slack` 就用其带符号和（-0.3453 + -0.1066 =
#     -0.4519）；无则按 Design 行幅度取负兜底。
#
# 两个判据都从**真身脚本**抽出（不内嵌副本）：
#   * 扫描 awk 从 utils/dc_synth.sh 顶部 source 行号区段提取（sed 锚定 `if awk '`…`"$d/run.log"`）。
#   * TNS 块从 utils/synth/publish_qor.sh 的 PY heredoc 提取并按行号锚点切片。
# 另加合成用例（benign/real/rc/elab）与真实 GlueVal run.log/qor.rpt 双证。
set -uo pipefail
WT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SQ=${PROVFIX_SQ:-$WT/wt/sq-split/logs/synth}
SRC_L=${PROVFIX_SRC_L:-$SQ/ip_bottomup-SqCam24GlueVal/nodes/sq_cam}
T=${SCANFP_TMP:-/tmp/scanfp-selftest}
mkdir -p "$T"
FAIL=0
ok(){ printf 'PASS  %s\n' "$*"; }
bad(){ printf 'FAIL  %s\n' "$*"; FAIL=1; }

# ---- 提取严格扫描 awk（真身 dc_synth.sh，不内嵌副本）-------------------------
# 锚点：`if awk '` 起、`"$d/run.log"; then` 讫。抽出行号区间喂给 awk -f。
DC="$WT/utils/dc_synth.sh"
LO=$(rg -n "if awk '" "$DC" | head -1 | cut -d: -f1)
HI=$(rg -n 'run\.log"; then' "$DC" | head -1 | cut -d: -f1)
[ -n "$LO" ] && [ -n "$HI" ] || { echo "cannot locate strict-scan awk in $DC" >&2; exit 2; }
# 取 `if awk '`..`"$d/run.log"; then` 区段，剥两端：首行去 `  if awk '` 前缀与引号，
# 末行去 `"​$d/run.log"; then` 与 awk 程序结束引号 `'`。
sed -n "${LO},${HI}p" "$DC" \
  | sed "1s/.*if awk '//" \
  | sed 's#"\$d/run\.log"; then##' \
  | sed "s/END{exit !f}'[[:space:]]*\$/END{exit !f}/" > "$T/scan.awk"
[ -s "$T/scan.awk" ] || { echo "empty scan.awk" >&2; exit 2; }
bash -n "$DC" || { echo "dc_synth.sh syntax error" >&2; exit 2; }
# 用 awk -f 执行（$d/run.log 由调用方替换为 $1）
scan(){ # <run.log> -> rc 0=HIT(fail) 1=clean
  awk -f "$T/scan.awk" "$1"
}

# ---- 提取 TNS 块（真身 publish_qor.sh）---------------------------------------
PQ="$WT/utils/synth/publish_qor.sh"
python3 - "$PQ" "$T/tns_block.py" <<'PY'
import sys
src = open(sys.argv[1], encoding="utf-8").read()
# 取 `tns = None` 起到 `_lv = [float(...)]` 之前的 TNS 段
lo = src.index("tns = None")
hi = src.index("_lv = [float(x) for x in re.findall")
open(sys.argv[2], "w").write(src[lo:hi])
PY
[ -s "$T/tns_block.py" ] || { echo "empty tns_block.py" >&2; exit 2; }

# 把 TNS 块包成一个可复用脚本：喂一份 qor.rpt 路径（argv[1]）→ 打 tns。
# TNS 块自己 `_q = rd(os.path.join(d, "report", "qor.rpt"))`，所以要把 argv[1] 的
# qor.rpt 落到 <work>/report/qor.rpt，d 指向上级的 <work>。
{
  echo 'import os, re, sys, shutil'
  echo 'wns = None; wns_src = None'
  echo 'rd = lambda p: open(p, encoding="utf-8", errors="replace").read() if os.path.isfile(p) else ""'
  echo 'work = os.path.join(os.path.dirname(os.path.abspath(sys.argv[1])), ".work")'
  echo 'os.makedirs(os.path.join(work, "report"), exist_ok=True)'
  echo 'shutil.copyfile(sys.argv[1], os.path.join(work, "report", "qor.rpt"))'
  echo 'd = work'
  cat "$T/tns_block.py"
  echo 'print(round(tns, 6) if tns is not None else None)'
} > "$T/tns.py"

tns_of(){ # <qor.rpt path> -> tns
  python3 "$T/tns.py" "$1"
}

echo "== A. strict scan (CMD-013 benign) =="
# A1: real GlueVal run.log — old scan HIT, new scan must be CLEAN
if [ -f "$SRC_L/top_link/run.log" ]; then
  scan "$SRC_L/top_link/run.log"; r=$?
  [ $r -eq 1 ] && ok "A1 real GlueVal run.log CLEAN (was FAIL before fix)" \
               || bad "A1 real GlueVal run.log rc=$r (want clean)"
else
  echo "  (skip A1: no real fixture $SRC_L/top_link/run.log; set PROVFIX_SRC_L)"
fi
# synthetic cases
mk(){ printf '%s\n' "$2" > "$T/$1.log"; }
# benign: UID-101 warning + Error + CMD-013 continuation + BU_DONE + RC=0
printf 'Warning: Attribute '"'"'area'"'"' does not exist on design. (UID-101)\n' > "$T/benign.log"
printf 'Error: expected floating-point number but got ""\n' >> "$T/benign.log"
printf '\tUse error_info for more info. (CMD-013)\n' >> "$T/benign.log"
printf 'BU_DONE\nRC=0\n' >> "$T/benign.log"
# real: benign pair + a genuine Error line
printf 'Error: expected floating-point number but got ""\n' > "$T/real.log"
printf '\tUse error_info for more info. (CMD-013)\n' >> "$T/real.log"
printf 'Error: something real broke\nBU_DONE\nRC=0\n' >> "$T/real.log"
# rc nonzero
printf 'RC=3\n' > "$T/rc.log"
# elab
printf 'ELAB-320: pvl missing\nRC=0\n' > "$T/elab.log"

scan "$T/benign.log"; r=$?; [ $r -eq 1 ] && ok "A2 synthetic benign CLEAN" || bad "A2 benign rc=$r (want clean)"
scan "$T/real.log";    r=$?; [ $r -eq 0 ] && ok "A3 benign+real HIT (benign not masking real)" || bad "A3 real rc=$r (want hit)"
scan "$T/rc.log";      r=$?; [ $r -eq 0 ] && ok "A4 nonzero RC HIT" || bad "A4 rc rc=$r (want hit)"
scan "$T/elab.log";    r=$?; [ $r -eq 0 ] && ok "A5 ELAB-320 HIT" || bad "A5 elab rc=$r (want hit)"

echo "== B. TNS sign (publish_qor) =="
# B1: real GlueVal qor.rpt — Design line TNS=+0.4519, path-group sum=-0.4519 ⇒ tns must be -0.4519
if [ -f "$SRC_L/top_link/report/qor.rpt" ]; then
  v=$(tns_of "$SRC_L/top_link/report/qor.rpt")
  [ "$v" = "-0.4519" ] && ok "B1 real GlueVal qor.rpt tns=$v (was +0.4519)" || bad "B1 real tns=$v (want -0.4519)"
else
  echo "  (skip B1: no real qor.rpt fixture; set PROVFIX_SRC_L)"
fi
# B2: synthetic — path-group TNS present, Design line unsigned
printf "  Timing Path Group 'IN2REG'\n  -----------------------------------\n  Total Negative Slack:       -0.3453\n  -----------------------------------\n  Timing Path Group 'REG2OUT'\n  -----------------------------------\n  Total Negative Slack:       -0.1066\n  -----------------------------------\n  Design  WNS: 0.0517  TNS: 0.4519  Number of Violating Paths: 579\n" > "$T/qor_pg.rpt"
v=$(tns_of "$T/qor_pg.rpt")
[ "$v" = "-0.4519" ] && ok "B2 path-group sum tns=$v" || bad "B2 tns=$v (want -0.4519)"
# B3: no path-group section ⇒ fall back to Design-line magnitude, negative
printf "  Design  WNS: 0.0517  TNS: 0.4519  Number of Violating Paths: 579\n" > "$T/qor_dsg.rpt"
v=$(tns_of "$T/qor_dsg.rpt")
[ "$v" = "-0.4519" ] && ok "B3 design-line fallback tns=$v" || bad "B3 tns=$v (want -0.4519)"
# B4: all-zero TNS (no violations) ⇒ 0, not -0
printf "  Timing Path Group 'IN2OUT'\n  Total Negative Slack:        0.0000\n  Design  WNS: 0.0823  TNS: 0.0000  Number of Violating Paths: 0\n" > "$T/qor_zero.rpt"
v=$(tns_of "$T/qor_zero.rpt")
[ "$v" = "0.0" ] && ok "B4 zero-violation tns=$v" || bad "B4 tns=$v (want 0.0)"

echo
if [ $FAIL -eq 0 ]; then echo "ALL PASS"; else echo "FAILURES"; fi
exit $FAIL