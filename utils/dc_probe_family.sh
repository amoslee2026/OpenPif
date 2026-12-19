#!/usr/bin/env bash
# dc_probe_family.sh — 对已综合的 DC `.ddc` 做「指定家族」的定向时序探针（不重新综合）
#
# 为什么需要它：块级 `report_timing` 只报 **worst 家族** 的顶部路径；对同块里
# 非 worst 的家族（例：mdu 里的 `u_mul/*` 被 `u_div/*` 遮住），综合器根本没把
# effort 花在它们身上，直接引用其数会得到「伪天花板」（2026-12-02 R5 实测：
# 同一份 `openpif_mul.sv`，当 div 是 critical 时报 0.43，当 div 被换掉后 mul 成
# critical 并被优化到 0.34）。取非 worst 家族必须用本探针：只 `read_ddc` +
# `report_timing -to <家族寄存器>`，不重新 compile。
#
# 用法：
#   bash utils/dc_probe_family.sh --ddc <remote .ddc 绝对路径> --family 'u_mul'
#        [--top openpif_mdu_top] [--period 0.4] [--n 4] [--mem 16000] [--out DIR]
#
# 产物：本地 `<out>/family_timing.rpt`、`family_paths.tsv`（slack/arrival/levels/start/end）
#       与 stdout 的「每个 (start,end) 只留最差一条」表；退出码 0 = 成功。
set -uo pipefail

SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SRC")/.." && pwd)
cd "$ROOT" || exit 2
# EDA 路径/module 的唯一来源
[ -f config/eda_tools.sh ] && . config/eda_tools.sh

HOST=${DC_HOST:-${EDA_NODE:-远端节点}}
DDC=""; FAMILY=""; TOP=openpif_mdu_top; PERIOD=0.4; N=4; MEM=16000; OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --ddc)     DDC=$2; shift 2 ;;
    --family)  FAMILY=$2; shift 2 ;;
    --top)     TOP=$2; shift 2 ;;
    --period)  PERIOD=$2; shift 2 ;;
    --n)       N=$2; shift 2 ;;
    --mem)     MEM=$2; shift 2 ;;
    --out)     OUT=$2; shift 2 ;;
    -h|--help) sed -n '2,20p' "$SRC"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -n "$DDC" ] && [ -n "$FAMILY" ] || { echo "usage: $0 --ddc <remote .ddc> --family <regex> [--top T] [--period P]" >&2; exit 2; }
TS=$(date +%Y%m%d-%H%M%S)
TAG=probe-${FAMILY//[^A-Za-z0-9_]/_}-$TS
OUT=${OUT:-logs/synth/probe/$TAG}
mkdir -p "$OUT"

REMOTE_HOME=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" 'echo $HOME' 2>/dev/null || true)
[ -z "$REMOTE_HOME" ] && { echo "[probe] cannot resolve remote HOME" >&2; exit 3; }
# 私有根：绝不落到 /home（I-418）也绝不复用别人的 src（I-257）
RD=${DC_PROBE_RROOT:-${EDA_WORKROOT:-$HOME/eda/<EDA_USER>}/${EDA_PROJ_DIR:?set EDA_PROJ_DIR}/pd/designs/probe}/$TAG
LAUNCHER="$REMOTE_HOME/${EDA_DC_LOCAL_LAUNCHER_REL:-edatools/dc/run_dc_local.sh}"
# 库路径单一来源：优先环境/ DC_DB_REMOTE，其次从 utils/dc_synth.sh 的默认值里取
# （避免在本脚本里再抄一份 PDK 绝对路径）。
if [ -z "${DC_DB_REMOTE:-}" ] && [ -f utils/dc_synth.sh ]; then
  DC_DB_REMOTE=$(sed -n 's/^DC_DB_REMOTE=${DC_DB_REMOTE:-\(.*\)}$/\1/p' utils/dc_synth.sh | head -1)
fi
[ -n "${DC_DB_REMOTE:-}" ] || { echo "[probe] 无法确定 DC_DB：请设 DC_DB_REMOTE 或检查 utils/dc_synth.sh" >&2; exit 2; }
LIC=${DC_LICENSE:-${EDA_DC_SITE_LICENSE:-}}

# 家族正则里的 tcl 特殊字符需转义（只保留正则本身）
FAM_TCL=$(printf '%s' "$FAMILY" | sed 's/[][\\.^$*+?(){}|]/\\&/g' | sed 's/\\\\/\\/g')

cat > "$OUT/probe.tcl" <<EOF
set_app_var sh_enable_page_mode false
set target_library [list \$env(DC_DB)]
set link_library [concat "*" \$target_library]
define_design_lib WORK -path ./WORK
read_ddc \$env(DDC)
link
current_design $TOP
set_verification_top
set clk_port ""
foreach p {clk_i clk sys_clk_i} {
  if {[llength [get_ports -quiet \$p]] > 0} { set clk_port \$p; break }
}
if {\$clk_port ne ""} {
  create_clock -name clk -period $PERIOD [get_ports \$clk_port]
  set_clock_uncertainty 0.05 [all_clocks]
} else {
  puts "PROBE-WARN: no clock port; report will be unconstrained"
}
set fam_dp [get_pins -hier -quiet -filter "full_name =~ *$FAM_TCL*_reg*/D"]
if {[sizeof_collection \$fam_dp] == 0} { set fam_dp [get_pins -hier -quiet -filter "full_name =~ *$FAM_TCL*"] }
puts "PROBE-INFO: family=$FAMILY matched_pins=[sizeof_collection \$fam_dp]"
if {[sizeof_collection \$fam_dp] == 0} { puts "PROBE-ERROR: no pins matched"; exit 3 }
report_timing -max_paths 80 -nworst 5 -to \$fam_dp > family_timing.rpt
puts "PROBE-DONE"
exit
EOF
cat > "$OUT/run.sh" <<EOF
#!/bin/bash
export DC_DB=$DC_DB_REMOTE
export DDC=$DDC
[ -n "$LIC" ] && export DC_LICENSE='$LIC'
"$LAUNCHER" -f ./probe.tcl > probe.log 2>&1
echo "RC=\$?" >> probe.log
EOF
chmod +x "$OUT/run.sh"

ssh "$HOST" "mkdir -p $RD" >/dev/null 2>&1 || { echo "[probe] mkdir remote failed" >&2; exit 3; }
rsync -a "$OUT/probe.tcl" "$OUT/run.sh" "$HOST:$RD/" >/dev/null || { echo "[probe] rsync failed" >&2; exit 3; }
JID=$(ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bsub -q \${QUEUE:-rhel8} -n $N -R 'order[r15s]' -R 'rusage[mem=$MEM]' -cwd $RD -J dcprobe_$(whoami)_${TAG##*-} ./run.sh" 2>&1 | sed -n 's/Job <\([0-9]*\)>.*/\1/p')
[ -z "$JID" ] && { echo "[probe] bsub failed" >&2; exit 3; }
echo "[probe] job=$JID family=$FAMILY ddc=$DDC"
while :; do
  st=$(ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -noheader $JID 2>/dev/null | awk '{print \$3}'")
  case "$st" in RUN*|PEND*) sleep 20 ;; *) break ;; esac
done
rsync -a "$HOST:$RD/family_timing.rpt" "$OUT/" 2>/dev/null || { echo "[probe] no family_timing.rpt (see $HOST:$RD/probe.log)" >&2; exit 4; }
rsync -a "$HOST:$RD/probe.log" "$OUT/" 2>/dev/null || true

python3 - "$OUT/family_timing.rpt" "$OUT/family_paths.tsv" <<'PY'
import re, sys
rpt, tsv = sys.argv[1], sys.argv[2]
L = open(rpt, errors="replace").read().splitlines()
rows, i = [], 0
while i < len(L):
    if L[i].strip().startswith("Startpoint:"):
        sp = L[i].split(":", 1)[1].strip(); ep = ""; arr = None; sl = None; lv = 0; j = i + 1
        while j < min(len(L), i + 600):
            s = L[j].strip()
            if s.startswith("Endpoint:"): ep = s.split(":", 1)[1].strip()
            m = re.search(r"data arrival time\s+(-?[0-9.]+)$", s)
            if m and arr is None: arr = float(m.group(1))
            m = re.search(r"slack \((?:VIOLATED|MET)\)\s+(-?[0-9.]+)", s)
            if m: sl = float(m.group(1)); break
            if re.match(r"^[A-Za-z_\\\[\]0-9/\.]+/", s) and "(" in s: lv += 1
            j += 1
        rows.append((sl, arr, lv, sp, ep)); i = j + 1
    else:
        i += 1
with open(tsv, "w") as f:
    f.write("slack_ns\tarrival_ns\tlevels\tstartpoint\tendpoint\n")
    for r in rows:
        f.write("%s\t%s\t%d\t%s\t%s\n" % r)
seen, shown = set(), 0
print("slack_ns  arrival_ns  levels  startpoint -> endpoint")
for sl, arr, lv, sp, ep in rows:
    key = (sp.split("[")[0], ep.split("[")[0])
    if key in seen: continue
    seen.add(key); shown += 1
    print("%-9s %-11s %-7d %s -> %s" % (sl, arr, lv, sp, ep))
    if shown >= 8: break
if not rows:
    sys.exit("no timing paths parsed")
PY
RC=$?
echo "[probe] artifacts: $OUT/family_timing.rpt $OUT/family_paths.tsv"
exit $RC
