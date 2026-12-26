#!/usr/bin/env bash
# dc_qor SDC provenance / netlist publish self-test (fully offline, synthetic fixtures).
#
# Why: blocks/glue dc_qor.json used to publish netlist=null / rtl_fp_global absent and
# glue (link+early-tcl) published sdc_file=null / sdc_sha256=null with valid=true.
# P0-3 adds the explicit early-SDC provenance contract:
#   * dc_synth.sh --early-sdc / EARLY_SDC_FILE -> canonical SDC_FILE_EFFECTIVE + full SDC_SHA
#     while keeping constraint_track=early;
#   * bu_top.tcl.in logs `BU_SDC: source ... rel=<rel> sha256=<full sha>` (+ report artifact);
#   * publish_qor.sh emits sdc_provenance=ok|missing|mismatch|invalid, validates canonical
#     path/hash and BU_SDC, fail-closed for new link runs (DC_SDC_CONTRACT=1);
#   * dc_synth.sh --republish recovers old provenance or marks historical missing;
#   * ip_reuse.py glue reuse rejects null/mismatched/non-canonical SDC provenance.
#
# Tests (all synthetic; never depends on removed wt/sq-split logs; never mutates source logs):
#   T1 blocks + netlist present   -> netlist.v copied, rtl_fp_global set.
#   T2 blocks + netlist missing   -> netlist=None, warn netlist_not_published, still valid.
#   T3 glue link (historical)     -> netlist.v copied from <wd>/netlist (no contract env).
#   T4 fingerprint alignment      -> rtl_fp_global == ip_reuse_rtl.global_rtl_fp().
#   T5 link glue valid + CMD-013  -> strict contract with matching SDC, valid=true, no invalid.
#   T6 CMD-013 classified benign  -> error_count=0, benign_error_count>=1.
#   T7 real error still invalid   -> errors=1, valid=false, CMD-013 stayed benign.
#   T8 early-SDC valid            -> sdc_file canonical, full sha, constraint_track=early, ok.
#   T9 early track without SDC    -> sdc_provenance_missing, strict link invalid, no fabricate.
#   T10 republish                 -> recovers old provenance; old null stays null+missing;
#                                    --early-sdc recovers explicitly.
#   T11 BU_SDC rel/sha mismatch   -> sdc_provenance_mismatch, warning, strict invalid.
#   T12 non-canonical sdc_file    -> sdc_provenance_invalid, strict invalid.
#   T13 glue reuse provenance     -> ip_reuse.py check rejects null/mismatch/non-canonical,
#                                    accepts matching provenance.
#   T14 glue dry-run render       -> bu.tcl has canonical @SDC_REL@/@SDC_SHA@, BU_SDC line,
#                                    canonical DEFINES_NORM (no duplicated SYNTHESIS).
#   T15 synth_flow top dry-run + finalize provenance -> top_bu.tcl explicit selected SDC;
#                                    finalize sdc_file_used/sdc_sha256_used vs known_sdc_hashes,
#                                    BU_SDC mismatch marks invalid.
set -uo pipefail
WT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T="${PROVFIX_TMP:-/tmp/provfix-selftest}/run-$$"
mkdir -p "$T"
FAIL=0
ok(){ printf 'PASS  %s\n' "$*"; }
bad(){ printf 'FAIL  %s\n' "$*"; FAIL=1; }

# ---- publish_qor 真身 source ----
PQ_SRC="$WT/utils/synth/publish_qor.sh"
[ -f "$PQ_SRC" ] || { echo "no $PQ_SRC"; exit 2; }
{
  echo '__log(){ :; }'
  cat "$PQ_SRC"
} > "$T/publish_qor.sh"
bash -n "$T/publish_qor.sh" || { echo "publish_qor.sh syntax error"; exit 2; }
echo "publish_qor: $PQ_SRC ($(wc -l < "$PQ_SRC") lines)"

SDC_BLOCK_REL=utils/synth/sdc/openpif_block_0p4.sdc
SDC_TOP_REL=designs/sdc/openpif_core_signoff_0p4.sdc
SDC_BLOCK_SHA=$(sha256sum "$WT/$SDC_BLOCK_REL" | awk '{print $1}')
SDC_TOP_SHA=$(sha256sum "$WT/$SDC_TOP_REL" | awk '{print $1}')
FP_GLOBAL=$(cd "$WT" && python3 -c 'import sys; sys.path.insert(0,"utils/synth"); from ip_reuse_rtl import global_rtl_fp; print(global_rtl_fp())' 2>/dev/null)
echo "SDC_BLOCK_SHA=$SDC_BLOCK_SHA"
echo "SDC_TOP_SHA=$SDC_TOP_SHA"
echo "FP_GLOBAL=$FP_GLOBAL"

# ---- synthetic fixture builders ----
write_reports(){ # <wd_dir> <wns> <slack> <status>
  local d=$1 wns=$2 slack=$3 status=$4
  mkdir -p "$d/report" "$d/netlist"
  cat > "$d/report/qor.rpt" <<EOF
Design  WNS: $wns  TNS: 0.0000  Number of Violating Paths: 0
Levels of Logic: 4.00
Overall Compile Wall Clock Time: 10.0
Overall Compile Time: 5.0
Total Negative Slack: 0.0000
EOF
  cat > "$d/report/timing.rpt" <<EOF
Startpoint: u_a/q_reg
Endpoint: u_b/d_reg
  Path Group: clk
  slack ($status) $slack
EOF
  cat > "$d/report/area.rpt" <<EOF
Number of cells: 100
Total cell area: 1234.50
EOF
}
mk_block(){ # <out> <wd> <top> <with_nl:0|1>
  local out=$1 wd=$2 top=$3 nl=$4
  local d="$out/$2"
  mkdir -p "$out"
  write_reports "$d" "0.0000" "0.000" "MET"
  printf 'module %s; endmodule\n' "$top" > "$d/netlist/$top.syn.v"
  [ "$nl" = 0 ] && mv "$d/netlist/$top.syn.v" "$T/.stale.nl.$$.$(basename "$d")" 2>/dev/null
  printf 'RC=0\nBU_DONE\n' > "$d/run.log"
  printf 'job 1\n' > "$out/jobs.txt"
  printf 'deadbeef  filelist\n' > "$out/filelist.sha256"
}
mk_glue(){ # <out> <bu_sdc_line_or_empty> <extra_log_or_empty> [top]
  local out=$1 bu=$2 extra=$3 top=${4:-openpif_core_top}
  local d="$out/top_link"
  mkdir -p "$out"
  write_reports "$d" "0.0000" "-0.010" "VIOLATED"
  printf 'module %s; endmodule\n' "$top" > "$d/netlist/$top.syn.v"
  {
    echo "RC=0"
    [ -n "$bu" ] && printf '%s\n' "$bu"
    [ -n "$extra" ] && printf '%s\n' "$extra"
    echo "BU_DONE"
  } > "$d/run.log"
  printf 'job 1\n' > "$out/jobs.txt"
  printf 'deadbeef  filelist\n' > "$out/filelist.sha256"
}

# ---- run one publish_qor case ----
run_case(){ # <out> <wd> <stage> [KEY=VAL ...]
  local out=$1 wd=$2 stage=$3; shift 3
  (
    cd "$WT" || exit 2
    export OUT="$out" TOP=openpif_core_top STAGE="$stage"
    export WD_COMPILE="top_compile" WD_HIER="top_hier"
    export LATEST="" LATEST_BASE="" PUBLISH_FAIL="" COLLECT_FAIL="" FL_SHA_BAD=""
    export RUN_TAG="" BLK_MODE="compile"
    export RTL_FP="deadbeef_rtl_fp" RTL_FP_GLOBAL="$FP_GLOBAL" FILELIST_SHA="f"
    export AGENT_TAG="selftest" EFFORT="full" PERIOD="0.4" SYN_DEFINES="SYNTHESIS"
    export DC_MC="8" UNC_NS="0.05" UNC_HOLD_NS="0.03" T0="$(date +%s)"
    export SRAM_VIEW="blackbox" IN_DELAY="0.030" OUT_DELAY="0.040" IO_MIN="0.005"
    export DC_AREA_OPT="1" AREA_OPT="1" DC_EXTRA_OPTS=""
    export DC_RROOT_EXPORT="/rroot" DC_HOST_EFFECTIVE="login01" EARLY_TCL_EFFECTIVE=""
    export SDC_FILE_EFFECTIVE="" SDC_SHA="" SELF_PATH="" SELF_SHA=""
    export DC_SDC_CONTRACT="" SDC_PROVENANCE_STRICT="" SDC_PROVENANCE_ALLOW_MISSING="" DC_REPUBLISH=""
    if [ "$#" -gt 0 ]; then export "$@"; fi
    source "$T/publish_qor.sh"
    publish_qor
  ) > "$out.stdout" 2> "$out.stderr"
  echo "$?" > "$out.rc"
}

# ===================== T1: blocks + netlist present =====================
O=$T/t1; mk_block "$O" "blk_test_l2" "openpif_l2_top" 1
run_case "$O" "blk_test_l2" "blocks" TOP=openpif_l2_top
q="$O/dc_qor.json"
[ -s "$O/netlist.v" ] && ok "T1 netlist.v copied ($(stat -c %s "$O/netlist.v")B)" || bad "T1 netlist.v missing"
python3 - "$q" <<'PY' || bad "T1 netlist field"
import json,sys
q=json.load(open(sys.argv[1]))
assert q.get("valid") is True, (q.get("invalid_reason"), q.get("warnings"))
assert q.get("netlist")=="netlist.v", q.get("netlist")
assert q.get("netlist_bytes",0)>0, q.get("netlist_bytes")
assert "netlist_not_published" not in (q.get("warnings") or []), q.get("warnings")
PY
python3 - "$q" <<'PY' || bad "T1 rtl_fp_global"
import json,sys
q=json.load(open(sys.argv[1]))
assert (q.get("provenance") or {}).get("rtl_fp_global"), "rtl_fp_global missing"
PY

# ===================== T2: blocks + netlist missing =====================
O=$T/t2; mk_block "$O" "blk_test_l2" "openpif_l2_top" 0
run_case "$O" "blk_test_l2" "blocks" TOP=openpif_l2_top
q="$O/dc_qor.json"
[ ! -e "$O/netlist.v" ] && ok "T2 no netlist.v (correct)" || bad "T2 netlist.v should be absent"
python3 - "$q" <<'PY' || bad "T2 missing-netlist fields"
import json,sys
q=json.load(open(sys.argv[1]))
assert q.get("netlist") is None, q.get("netlist")
assert q.get("netlist_bytes",0)==0, q.get("netlist_bytes")
assert "netlist_not_published" in (q.get("warnings") or []), q.get("warnings")
assert "netlist_not_published" not in (q.get("invalid_reason") or ""), q.get("invalid_reason")
assert q.get("valid") is True, q.get("invalid_reason")
PY

# ===================== T3: glue (link + early-tcl) historical =====================
O=$T/t3
mk_glue "$O" "BU_SDC: source ../../src/$SDC_BLOCK_REL period=0.4 ns bus_ratio=1" ""
run_case "$O" "top_link" "link"
q="$O/dc_qor.json"
[ -s "$O/netlist.v" ] && ok "T3 netlist.v copied ($(stat -c %s "$O/netlist.v")B)" || bad "T3 netlist.v missing"
python3 - "$q" <<'PY' || bad "T3 glue netlist field"
import json,sys
q=json.load(open(sys.argv[1]))
assert q.get("netlist")=="netlist.v", q.get("netlist")
assert q.get("netlist_bytes",0)>0, q.get("netlist_bytes")
# historical (no DC_SDC_CONTRACT) link missing SDC stays valid but is explicitly marked missing.
pv=q.get("provenance") or {}
assert pv.get("sdc_provenance")=="missing", pv.get("sdc_provenance")
assert "sdc_provenance_missing" in (q.get("warnings") or []), q.get("warnings")
assert q.get("valid") is True, q.get("invalid_reason")
PY
ok "T3 historical link marked sdc_provenance=missing (not silent null)"

# ===================== T4: fingerprint alignment =====================
python3 - "$T/t1/dc_qor.json" "$FP_GLOBAL" <<'PY' || bad "T4 fingerprint alignment"
import json,sys
q=json.load(open(sys.argv[1]))
g=(q.get("provenance") or {}).get("rtl_fp_global")
assert g==sys.argv[2], (g, sys.argv[2])
PY
ok "T4 rtl_fp_global aligned"

# ===================== T5/T6: link glue valid + CMD-013 benign =====================
O=$T/t5
BU_NEW="BU_SDC: source ../../src/$SDC_BLOCK_REL rel=$SDC_BLOCK_REL sha256=$SDC_BLOCK_SHA period=0.4 ns bus_ratio=1"
mk_glue "$O" "$BU_NEW" $'Error: expected floating-point number but got ""\nUse error_info for more info. (CMD-013)'
run_case "$O" "top_link" "link" DC_SDC_CONTRACT=1 EARLY_TCL_EFFECTIVE=top_link \
  SDC_FILE_EFFECTIVE="$SDC_BLOCK_REL" SDC_SHA="$SDC_BLOCK_SHA"
q="$O/dc_qor.json"
python3 - "$q" <<'PY' || bad "T5 link glue valid"
import json,sys
q=json.load(open(sys.argv[1]))
assert q.get("valid") is True, (q.get("valid"), q.get("invalid_reason"), q.get("warnings"))
assert q.get("invalid_reason") is None, q.get("invalid_reason")
assert q.get("stage")=="link", q.get("stage")
assert "sdc_provenance_missing" not in (q.get("invalid_reason") or ""), q.get("invalid_reason")
assert q.get("netlist")=="netlist.v", q.get("netlist")
assert q.get("netlist_bytes",0)>0, q.get("netlist_bytes")
assert q.get("qor_report") is True, q.get("qor_report")
PY
ok "T5 link glue valid with strict SDC provenance + netlist+report"
python3 - "$q" <<'PY' || bad "T6 CMD-013 benign classification"
import json,sys
q=json.load(open(sys.argv[1]))
assert q.get("error_count")==0, ("real errors leaked", q.get("errors"))
assert q.get("benign_error_count",0)>=1, q.get("benign_errors")
assert any("floating-point" in e for e in (q.get("benign_errors") or [])), q.get("benign_errors")
PY
ok "T6 CMD-013 classified benign (error_count=0, benign_error_count>=1)"

# ===================== T7: real error still invalid =====================
O=$T/t7
mk_glue "$O" "$BU_NEW" $'Error: expected floating-point number but got ""\nUse error_info for more info. (CMD-013)\nError: inject-selftest real failure (LINK-99)'
run_case "$O" "top_link" "link" DC_SDC_CONTRACT=1 EARLY_TCL_EFFECTIVE=top_link \
  SDC_FILE_EFFECTIVE="$SDC_BLOCK_REL" SDC_SHA="$SDC_BLOCK_SHA"
q="$O/dc_qor.json"
python3 - "$q" <<'PY' || bad "T7 real error still invalid"
import json,sys
q=json.load(open(sys.argv[1]))
assert q.get("valid") is False, q.get("valid")
assert q.get("error_count")==1, q.get("error_count")
assert "errors=1" in (q.get("invalid_reason") or ""), q.get("invalid_reason")
assert any("LINK-99" in e for e in (q.get("errors") or [])), q.get("errors")
assert q.get("benign_error_count",0)>=1, q.get("benign_errors")
PY
ok "T7 real error not masked (errors=1)"

# ===================== T8: early-SDC valid =====================
O=$T/t8
mk_glue "$O" "$BU_NEW" ""
run_case "$O" "top_link" "link" DC_SDC_CONTRACT=1 EARLY_TCL_EFFECTIVE=top_link \
  SDC_FILE_EFFECTIVE="$SDC_BLOCK_REL" SDC_SHA="$SDC_BLOCK_SHA"
q="$O/dc_qor.json"
python3 - "$q" "$SDC_BLOCK_REL" "$SDC_BLOCK_SHA" <<'PY' || bad "T8 early-SDC provenance"
import json,sys
q=json.load(open(sys.argv[1])); pv=q.get("provenance") or {}
rel, sha = sys.argv[2], sys.argv[3]
assert q.get("valid") is True, (q.get("invalid_reason"), q.get("warnings"))
assert pv.get("sdc_file")==rel, pv.get("sdc_file")
assert pv.get("sdc_sha256")==sha, pv.get("sdc_sha256")
assert pv.get("sdc_provenance")=="ok", pv.get("sdc_provenance")
assert pv.get("sdc_provenance_source")=="driver_env", pv.get("sdc_provenance_source")
assert pv.get("constraint_track")=="early", pv.get("constraint_track")
assert not any(w.startswith("sdc_provenance_") for w in (q.get("warnings") or [])), q.get("warnings")
PY
ok "T8 early-SDC valid: canonical rel + full sha + track=early + status=ok"

# ===================== T9: early track without SDC (fail-closed) =====================
O=$T/t9
mk_glue "$O" "$BU_NEW" ""
run_case "$O" "top_link" "link" DC_SDC_CONTRACT=1 EARLY_TCL_EFFECTIVE=top_link
q="$O/dc_qor.json"
python3 - "$q" <<'PY' || bad "T9 early track without SDC must fail closed"
import json,sys
q=json.load(open(sys.argv[1])); pv=q.get("provenance") or {}
assert pv.get("sdc_provenance")=="missing", pv.get("sdc_provenance")
assert pv.get("sdc_file") is None, pv.get("sdc_file")
assert pv.get("sdc_sha256") is None, pv.get("sdc_sha256")
assert pv.get("constraint_track")=="early", pv.get("constraint_track")
assert "sdc_provenance_missing" in (q.get("warnings") or []), q.get("warnings")
assert "bu_sdc_present_but_driver_env_missing" in (pv.get("sdc_provenance_detail") or ""), pv
assert q.get("valid") is False, q.get("valid")
assert "sdc_provenance_missing" in (q.get("invalid_reason") or ""), q.get("invalid_reason")
PY
ok "T9 early track without SDC: explicit missing + strict invalid (no fabricate)"

# ===================== T10: republish recovery / historical missing =====================
_republicate(){ # <out> [extra dc_synth args...]
  local out=$1; shift
  ( cd "$WT" && bash utils/dc_synth.sh --republish --out "$out" --stage link --top openpif_core_top "$@" ) \
    > "$out.republish.stdout" 2> "$out.republish.stderr"
}
# T10a: old provenance present -> recovered
O=$T/t10a
mk_glue "$O" "BU_SDC: source ../../src/$SDC_BLOCK_REL period=0.4 ns bus_ratio=1" ""
python3 - "$O/dc_qor.json" "$SDC_BLOCK_REL" "$SDC_BLOCK_SHA" <<'PY'
import json,sys
json.dump({"valid": True, "stage": "link", "top": "openpif_core_top", "run": "top_link",
           "provenance": {"sdc_file": sys.argv[2], "sdc_sha256": sys.argv[3],
                          "constraint_track": "early"}},
          open(sys.argv[1], "w"), indent=2)
PY
_republicate "$O"
q="$O/dc_qor.json"
python3 - "$q" "$SDC_BLOCK_REL" "$SDC_BLOCK_SHA" <<'PY' || bad "T10a republish recover old provenance"
import json,sys
q=json.load(open(sys.argv[1])); pv=q.get("provenance") or {}
assert pv.get("sdc_file")==sys.argv[2], pv.get("sdc_file")
assert pv.get("sdc_sha256")==sys.argv[3], pv.get("sdc_sha256")
assert pv.get("sdc_provenance")=="ok", pv.get("sdc_provenance")
assert pv.get("sdc_provenance_source")=="republish_recovered", pv.get("sdc_provenance_source")
assert pv.get("constraint_track")=="early", pv.get("constraint_track")
assert q.get("valid") is True, (q.get("invalid_reason"), q.get("warnings"))
PY
ok "T10a republish recovers old dc_qor provenance (track=early)"

# T10b: old null provenance -> stays null, explicit historical missing, valid unchanged
O=$T/t10b
mk_glue "$O" "BU_SDC: source ../../src/$SDC_BLOCK_REL period=0.4 ns bus_ratio=1" ""
python3 - "$O/dc_qor.json" <<'PY'
import json,sys
json.dump({"valid": True, "stage": "link", "top": "openpif_core_top", "run": "top_link",
           "provenance": {"sdc_file": None, "sdc_sha256": None,
                          "constraint_track": "early"}},
          open(sys.argv[1], "w"), indent=2)
PY
_republicate "$O"
q="$O/dc_qor.json"
python3 - "$q" <<'PY' || bad "T10b republish historical null"
import json,sys
q=json.load(open(sys.argv[1])); pv=q.get("provenance") or {}
assert pv.get("sdc_file") is None, pv.get("sdc_file")
assert pv.get("sdc_sha256") is None, pv.get("sdc_sha256")
assert pv.get("sdc_provenance")=="missing", pv.get("sdc_provenance")
assert pv.get("sdc_provenance_source")=="republish_historical_missing", pv.get("sdc_provenance_source")
assert "unrecoverable" in (pv.get("sdc_provenance_note") or ""), pv.get("sdc_provenance_note")
assert pv.get("constraint_track")=="early", pv.get("constraint_track")
assert "sdc_provenance_missing" in (q.get("warnings") or []), q.get("warnings")
assert "sdc_provenance_historical_unrepairable" in (q.get("warnings") or []), q.get("warnings")
assert q.get("valid") is True, (q.get("invalid_reason"), q.get("warnings"))
PY
ok "T10b republish old null stays null + historical missing (no fabrication)"

# T10c: old null + explicit --early-sdc -> recovered
O=$T/t10c
mk_glue "$O" "BU_SDC: source ../../src/$SDC_BLOCK_REL period=0.4 ns bus_ratio=1" ""
python3 - "$O/dc_qor.json" <<'PY'
import json,sys
json.dump({"valid": True, "stage": "link", "top": "openpif_core_top", "run": "top_link",
           "provenance": {"sdc_file": None, "sdc_sha256": None,
                          "constraint_track": "early"}},
          open(sys.argv[1], "w"), indent=2)
PY
_republicate "$O" --early-sdc "$SDC_BLOCK_REL"
q="$O/dc_qor.json"
python3 - "$q" "$SDC_BLOCK_REL" "$SDC_BLOCK_SHA" <<'PY' || bad "T10c republish --early-sdc"
import json,sys
q=json.load(open(sys.argv[1])); pv=q.get("provenance") or {}
assert pv.get("sdc_file")==sys.argv[2], pv.get("sdc_file")
assert pv.get("sdc_sha256")==sys.argv[3], pv.get("sdc_sha256")
assert pv.get("sdc_provenance")=="ok", pv.get("sdc_provenance")
assert pv.get("constraint_track")=="early", pv.get("constraint_track")
assert q.get("valid") is True, (q.get("invalid_reason"), q.get("warnings"))
PY
ok "T10c republish --early-sdc recovers explicit provenance"

# ===================== T11: BU_SDC rel/sha mismatch =====================
O=$T/t11
BAD_BU="BU_SDC: source ../../src/$SDC_TOP_REL rel=$SDC_TOP_REL sha256=0000000000000000000000000000000000000000000000000000000000000000 period=0.4 ns bus_ratio=1"
mk_glue "$O" "$BAD_BU" ""
run_case "$O" "top_link" "link" DC_SDC_CONTRACT=1 EARLY_TCL_EFFECTIVE=top_link \
  SDC_FILE_EFFECTIVE="$SDC_BLOCK_REL" SDC_SHA="$SDC_BLOCK_SHA"
q="$O/dc_qor.json"
python3 - "$q" <<'PY' || bad "T11 BU_SDC mismatch"
import json,sys
q=json.load(open(sys.argv[1])); pv=q.get("provenance") or {}
assert pv.get("sdc_provenance")=="mismatch", pv.get("sdc_provenance")
assert "bu_sdc_rel=" in (pv.get("sdc_provenance_detail") or ""), pv.get("sdc_provenance_detail")
assert "bu_sdc_sha256_mismatch" in (pv.get("sdc_provenance_detail") or ""), pv.get("sdc_provenance_detail")
assert "sdc_provenance_mismatch" in (q.get("warnings") or []), q.get("warnings")
assert q.get("valid") is False, q.get("valid")
assert "sdc_provenance_mismatch" in (q.get("invalid_reason") or ""), q.get("invalid_reason")
PY
ok "T11 BU_SDC rel/sha mismatch: warning + strict invalid"

# ===================== T12: non-canonical sdc_file =====================
O=$T/t12
mk_glue "$O" "BU_SDC: source ../../src/$SDC_BLOCK_REL period=0.4 ns bus_ratio=1" ""
run_case "$O" "top_link" "link" DC_SDC_CONTRACT=1 EARLY_TCL_EFFECTIVE=top_link \
  SDC_FILE_EFFECTIVE="../../src/$SDC_BLOCK_REL" SDC_SHA="$SDC_BLOCK_SHA"
q="$O/dc_qor.json"
python3 - "$q" <<'PY' || bad "T12 non-canonical sdc_file"
import json,sys
q=json.load(open(sys.argv[1])); pv=q.get("provenance") or {}
assert pv.get("sdc_provenance")=="invalid", pv.get("sdc_provenance")
assert pv.get("sdc_file") is None, pv.get("sdc_file")
assert "sdc_provenance_invalid" in (q.get("warnings") or []), q.get("warnings")
assert q.get("valid") is False, q.get("valid")
assert "sdc_provenance_invalid" in (q.get("invalid_reason") or ""), q.get("invalid_reason")
PY
ok "T12 non-canonical sdc_file: invalid + strict invalid"

# ===================== T13: ip_reuse.py glue provenance gate =====================
R=$T/reuse; mkdir -p "$R/cand/top_link/netlist" "$R/cand/top_link/report"
printf 'ddc' > "$R/cand/top_link/netlist/openpif_core_top.ddc"
printf 'syn' > "$R/cand/top_link/netlist/openpif_core_top.syn.v"
printf 'qor' > "$R/cand/top_link/report/qor.rpt"
printf 'child' > "$R/child.ddc"
( cd "$WT" && python3 utils/synth/ip_reuse.py make-key --key-out "$R/key.json" \
    --kind glue --node top --synth-top openpif_core_top --sdc "$SDC_BLOCK_REL" \
    --bu-top utils/synth/bu_top.tcl.in --child "l2=$R/child.ddc" \
    --period 0.4 --effort full --vt 1 --sram-view blackbox \
    --in-delay 0.030 --out-delay 0.040 --io-min 0.005 \
    --unc-setup 0.05 --unc-hold 0.03 --defines "SYNTHESIS" \
    --compile-strategy area_min ) >/dev/null || bad "T13 make-key"
cp -f "$R/key.json" "$R/cand/reuse_meta.json"
_reuse_set(){ # <sdc_file_or_NULL> <sdc_sha_or_NULL>
  python3 - "$R/cand/dc_qor.json" "$1" "$2" <<'PY'
import json,sys
sf, sh = sys.argv[2], sys.argv[3]
json.dump({"valid": True, "stage": "link", "top": "openpif_core_top", "run": "top_link",
           "provenance": {"sdc_file": None if sf == "NULL" else sf,
                          "sdc_sha256": None if sh == "NULL" else sh,
                          "constraint_track": "early"}},
          open(sys.argv[1], "w"), indent=2)
PY
}
_reuse_check(){
  ( cd "$WT" && python3 utils/synth/ip_reuse.py check --key "$R/key.json" --cand "$R/cand" ) > "$R/out" 2>/dev/null
  echo $? > "$R/rc"
}
_reuse_set "$SDC_BLOCK_REL" "$SDC_BLOCK_SHA"; _reuse_check
[ "$(cat "$R/rc")" = 0 ] && grep -q '^REUSE' "$R/out" && ok "T13a glue reuse accepts matching provenance" || bad "T13a glue reuse matching provenance rejected: $(cat "$R/out")"
_reuse_set "$SDC_BLOCK_REL" "NULL"; _reuse_check
[ "$(cat "$R/rc")" = 1 ] && grep -q 'sdc_sha256_null' "$R/out" && ok "T13b glue reuse rejects null sdc_sha256" || bad "T13b null sdc_sha not rejected: $(cat "$R/out")"
_reuse_set "$SDC_BLOCK_REL" "0000000000000000000000000000000000000000000000000000000000000000"; _reuse_check
[ "$(cat "$R/rc")" = 1 ] && grep -q 'sdc_sha_mismatch' "$R/out" && ok "T13c glue reuse rejects mismatched sdc_sha256" || bad "T13c mismatch not rejected: $(cat "$R/out")"
_reuse_set "../../src/$SDC_BLOCK_REL" "$SDC_BLOCK_SHA"; _reuse_check
[ "$(cat "$R/rc")" = 1 ] && grep -q 'sdc_file_not_canonical' "$R/out" && ok "T13d glue reuse rejects non-canonical sdc_file" || bad "T13d non-canonical not rejected: $(cat "$R/out")"

# ===================== T14: glue dry-run render (ip_bottomup) =====================
DRY=$T/dryglue; mkdir -p "$DRY"
( cd "$WT" && DC_RROOT=/tmp/selftest-rroot SYN_DEFINES="SYNTHESIS OPENPIF_CFG_SELFTEST" \
    bash utils/synth/ip_bottomup.sh --stage glue --dry-run --only top --out "$DRY" ) \
    > "$DRY.stdout" 2> "$DRY.stderr"
rc=$?
if [ $rc -ne 0 ]; then bad "T14 top glue dry-run failed rc=$rc: $(tail -3 "$DRY.stderr")"; else
  if python3 - "$DRY/nodes/top/bu.tcl" "$SDC_TOP_REL" "$SDC_TOP_SHA" <<'PY'
import re,sys
t=open(sys.argv[1],encoding="utf-8").read()
top_rel, top_sha = sys.argv[2], sys.argv[3]
assert "@SDC_" not in t, "unreplaced @SDC_ placeholder"
m=re.search(r'^set sdc_rel "([^"]+)"', t, re.M)
assert m and m.group(1)==top_rel, m.group(1) if m else "missing sdc_rel"
m=re.search(r'^set sdc_sha "([0-9a-f]{64})"', t, re.M)
assert m and m.group(1)==top_sha, m.group(1) if m else "missing sdc_sha"
assert "BU_SDC: source $sdc_file rel=$sdc_rel sha256=$sdc_sha" in t, "BU_SDC log line missing rel/sha"
assert "set defines [list SYNTHESIS OPENPIF_CFG_SELFTEST]" in t, "defines not canonical/deduped"
assert "SYNTHESIS SYNTHESIS" not in t, "duplicated SYNTHESIS"
PY
  then ok "T14 top glue bu.tcl has canonical SDC rel+sha, BU_SDC line, canonical DEFINES"
  else bad "T14 top bu.tcl SDC provenance"; fi
fi
DRY2=$T/dryglue_lsu; mkdir -p "$DRY2"
( cd "$WT" && DC_RROOT=/tmp/selftest-rroot SYN_DEFINES="OPENPIF_CFG_SELFTEST" \
    bash utils/synth/ip_bottomup.sh --stage glue --dry-run --only lsu --out "$DRY2" ) \
    > "$DRY2.stdout" 2> "$DRY2.stderr"
rc=$?
if [ $rc -ne 0 ]; then bad "T14 parent glue dry-run failed rc=$rc: $(tail -3 "$DRY2.stderr")"; else
  if python3 - "$DRY2/nodes/lsu/bu.tcl" "$SDC_BLOCK_REL" "$SDC_BLOCK_SHA" <<'PY'
import re,sys
t=open(sys.argv[1],encoding="utf-8").read()
rel, sha = sys.argv[2], sys.argv[3]
assert "@SDC_" not in t, "unreplaced @SDC_ placeholder"
m=re.search(r'^set sdc_rel "([^"]+)"', t, re.M)
assert m and m.group(1)==rel, m.group(1) if m else "missing sdc_rel"
m=re.search(r'^set sdc_sha "([0-9a-f]{64})"', t, re.M)
assert m and m.group(1)==sha, m.group(1) if m else "missing sdc_sha"
assert "set defines [list SYNTHESIS OPENPIF_CFG_SELFTEST]" in t, "defines not canonical"
PY
  then ok "T14b parent glue bu.tcl uses block SDC rel+sha + canonical DEFINES"
  else bad "T14b parent bu.tcl SDC provenance"; fi
fi

# ===================== T15: synth_flow top dry-run + finalize provenance =====================
mkdir -p "$T/bin"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/ssh"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/rsync"
chmod +x "$T/bin/ssh" "$T/bin/rsync"
SF=$WT/.omp/.tmp/provfix-sf-$$
mkdir -p "$SF/blocks/blk_l2_l2_top/netlist"
printf 'ddc' > "$SF/blocks/blk_l2_l2_top/netlist/openpif_l2_top.ddc"
( cd "$WT" && ssh(){ return 0; }; rsync(){ return 0; }; export -f ssh rsync; \
    PATH="$T/bin:$PATH" EDA_PROJ_DIR=selftest DC_HOST=stub DC_RROOT=/tmp/selftest-rroot \
    SYN_DEFINES="SYNTHESIS OPENPIF_CFG_TIMING" \
    bash utils/synth/synth_flow.sh --stage top --dry-run --blocks "l2:openpif_l2_top" \
      --out "$SF" --period 0.400 --effort full ) > "$SF.stdout" 2> "$SF.stderr"
rc=$?
if [ $rc -ne 0 ]; then bad "T15 synth_flow top dry-run failed rc=$rc: $(tail -5 "$SF.stderr")"; else
  if python3 - "$SF/top_bu.tcl" "$SDC_TOP_REL" "$SDC_TOP_SHA" <<'PY'
import re,sys
t=open(sys.argv[1],encoding="utf-8").read()
rel, sha = sys.argv[2], sys.argv[3]
assert "@SDC_" not in t, "unreplaced @SDC_ placeholder"
m=re.search(r'^set sdc_rel "([^"]+)"', t, re.M)
assert m and m.group(1)==rel, m.group(1) if m else "missing sdc_rel"
m=re.search(r'^set sdc_sha "([0-9a-f]{64})"', t, re.M)
assert m and m.group(1)==sha, m.group(1) if m else "missing sdc_sha"
assert "set defines [list SYNTHESIS OPENPIF_CFG_TIMING]" in t, "defines not canonical/deduped"
PY
  then ok "T15a synth_flow top dry-run renders explicit selected SDC rel+sha"
  else bad "T15a synth_flow top_bu.tcl SDC provenance"; fi
fi

_sf_prov_fixture(){ # <out>
  local out=$1
  mkdir -p "$out/top/top_link/report" "$out/top/top_link/netlist"
  cp -f "$T/t5/top_link/report/qor.rpt" "$out/top/top_link/report/qor.rpt"
  cp -f "$T/t5/top_link/report/timing.rpt" "$out/top/top_link/report/timing.rpt"
  cp -f "$T/t5/top_link/report/area.rpt" "$out/top/top_link/report/area.rpt"
  printf 'module openpif_core_top; endmodule\n' > "$out/top/top_link/netlist/openpif_core_top.syn.v"
  {
    echo "RC=0"
    echo "BU_SDC: source ../../src/$SDC_TOP_REL rel=$SDC_TOP_REL sha256=$SDC_TOP_SHA period=0.4 ns bus_ratio=1"
    echo "BU_SUMMARY top=openpif_core_top cells_mapped=100 unmapped_leaf=0 area_um2=1234.50"
    echo "BU_DONE"
  } > "$out/top/top_link/run.log"
  python3 - "$out/top/dc_qor.json" "$SDC_TOP_REL" "$SDC_TOP_SHA" <<'PY'
import json,sys
json.dump({"valid": True, "stage": "link", "top": "openpif_core_top", "run": "top_link",
           "provenance": {"sdc_file": sys.argv[2], "sdc_sha256": sys.argv[3],
                          "constraint_track": "early", "sdc_provenance": "ok"}},
          open(sys.argv[1], "w"), indent=2)
PY
}
SF2=$WT/.omp/.tmp/provfix-sf-fin-$$
_sf_prov_fixture "$SF2"
( cd "$WT" && EDA_PROJ_DIR=selftest bash utils/synth/synth_flow.sh --stage top --finalize-only \
    --out "$SF2" --period 0.400 --effort full --top openpif_core_top ) \
    > "$SF2.stdout" 2> "$SF2.stderr"
rc=$?
if [ $rc -ne 0 ]; then bad "T15b finalize-only failed rc=$rc: $(tail -5 "$SF2.stderr")"; else
  if python3 - "$SF2/dc_qor.json" "$SDC_TOP_REL" "$SDC_TOP_SHA" <<'PY'
import json,sys
q=json.load(open(sys.argv[1])); pv=q.get("provenance") or {}
rel, sha = sys.argv[2], sys.argv[3]
assert q.get("valid") is True, q
assert pv.get("sdc_file_used")==rel, pv.get("sdc_file_used")
assert pv.get("sdc_sha256_used")==sha, pv.get("sdc_sha256_used")
assert pv.get("constraint_track_used")=="early", pv.get("constraint_track_used")
assert pv.get("sdc_provenance")=="ok", pv.get("sdc_provenance")
assert pv.get("sdc_bu_rel")==rel, pv.get("sdc_bu_rel")
assert pv.get("sdc_bu_sha256")==sha, pv.get("sdc_bu_sha256")
k=pv.get("known_sdc_hashes") or {}
assert {"signoff","block","top_generated"} <= set(k), k
assert "sdc_sha256" not in pv, "old known-SDC map key must be renamed"
PY
  then ok "T15b finalize records sdc_file_used/sdc_sha256_used separately from known_sdc_hashes"
  else bad "T15b finalize provenance"; fi
fi
# fresh fixture + mutated BU_SDC sha -> finalize marks mismatch + invalid
SF3=$WT/.omp/.tmp/provfix-sf-fin3-$$
_sf_prov_fixture "$SF3"
python3 - "$SF3/top/top_link/run.log" "$SDC_TOP_SHA" <<'PY'
import sys
p, sha = sys.argv[1], sys.argv[2]
t = open(p).read().replace("sha256=" + sha, "sha256=" + "f" * 64)
open(p, "w").write(t)
PY
( cd "$WT" && EDA_PROJ_DIR=selftest bash utils/synth/synth_flow.sh --stage top --finalize-only \
    --out "$SF3" --period 0.400 --effort full --top openpif_core_top ) \
    > "$SF3.c.stdout" 2> "$SF3.c.stderr"
rc=$?
if [ $rc -ne 0 ]; then bad "T15c finalize-only (mismatch) failed rc=$rc"; else
  if python3 - "$SF3/dc_qor.json" <<'PY'
import json,sys
q=json.load(open(sys.argv[1])); pv=q.get("provenance") or {}
assert pv.get("sdc_provenance")=="mismatch", pv.get("sdc_provenance")
assert q.get("valid") is False, q.get("valid")
PY
  then ok "T15c finalize BU_SDC mismatch marks sdc_provenance=mismatch and invalid"
  else bad "T15c finalize BU_SDC mismatch"; fi
fi

# ===================== T16: dc_synth early-sdc CLI contract (offline) =====================
touch "$T/empty.tcl"
printf 'sdc' > "$T/outside.sdc"
_cli_case(){ # <label> <expect_rc> <pattern> <args...>
  local label=$1 erc=$2 pat=$3; shift 3
  ( cd "$WT" && AGENT_TAG=selftest bash utils/dc_synth.sh "$@" ) > "$T/cli.out" 2>&1
  local rc=$?
  if [ "$rc" = "$erc" ] && grep -q -- "$pat" "$T/cli.out"; then
    ok "$label"
  else
    bad "$label (rc=$rc want=$erc out=$(tail -2 "$T/cli.out" | tr '\n' ' '))"
  fi
}
_cli_case "T16a early-sdc + --sdc refused" 2 "互斥" \
  --stage link --top openpif_core_top --early-tcl "$T/empty.tcl" \
  --early-sdc "$SDC_BLOCK_REL" --sdc "$SDC_BLOCK_REL"
_cli_case "T16b early-sdc without early-tcl refused" 2 "early-tcl" \
  --stage link --top openpif_core_top --early-sdc "$SDC_BLOCK_REL"
_cli_case "T16c early-sdc missing file refused" 2 "not found" \
  --stage link --top openpif_core_top --early-tcl "$T/empty.tcl" \
  --early-sdc "$T/does-not-exist.sdc"
_cli_case "T16d early-sdc outside repo refused" 2 "仓库内" \
  --stage link --top openpif_core_top --early-tcl "$T/empty.tcl" \
  --early-sdc "$T/outside.sdc"

echo
if [ $FAIL -eq 0 ]; then echo "ALL PASS"; else echo "FAILURES"; fi
exit $FAIL
