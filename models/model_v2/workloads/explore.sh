#!/bin/sh
# Architecture exploration sweep for model_v2 (CoreMark hp10, full ITERS=10).
# Each row is one configuration; knobs are the env overrides in cfg.applyEnv.
# Output: TSV with cycles, score, IPC and the bottleneck counters.
set -eu
cd "$(dirname "$0")/.."
elf=${1:-cmd/coremark/testdata/coremark-hp10.elf}

run() {
  label=$1; cfg=$2; shift 2
  json=$(env "$@" go run ./cmd/coremark --elf "$elf" --cfg "$cfg" 2>/dev/null | tail -1)
  printf '%s\t%s\n' "$label" "$(printf '%s' "$json" | python3 -c '
import sys,json
d=json.load(sys.stdin)
print("\t".join(str(x) for x in [d["cfg"],d["cycles"],round(d["cm_per_mhz"],3),round(d["ipc"],3),d["mispredicts"],d["fetch_stall_cycles"],d["load_use_stalls"],d["iq_empty_cycles"],d["l1d_miss"],d["l2_miss"],d["l1i_miss"]]))
')"
}

printf 'label\tcfg\tcycles\tscore\tipc\tmispred\tfetch_stall\tloaduse\tiq_empty\tl1d_miss\tl2_miss\tl1i_miss\n'
run shipped_real openpif_real
run waypred openpif_waypred
run cand_b openpif_cand_b
run cand_a openpif_cand_a
run cand_c openpif_cand_c
run b_wide8 openpif_cand_b QY_WIDTH=8
run b_wide8_rob openpif_cand_b QY_WIDTH=8 QY_ROB=384 QY_PRFINT=512 QY_IQINT=192
run b_l1d128 openpif_cand_b QY_L1D_KB=128
run b_mshr32_l2 openpif_cand_b QY_MSHRD=32 QY_L2_LATENCY=6
run b_loaduse2 openpif_cand_b QY_LOADUSE_LAT=2
run b_brres4 openpif_cand_b QY_BRRES=4
run b_loop1024 openpif_cand_b QY_LOOPBUF_BYTES=1024 QY_LOOPBUF_READ=8
run b_fetch128 openpif_cand_b QY_FETCHBYTES=128 QY_IBUF=96
run b_prefetch openpif_cand_b QY_PFL1I=1
run b_all openpif_cand_b QY_WIDTH=8 QY_ROB=384 QY_PRFINT=512 QY_IQINT=192 QY_L1D_KB=128 QY_MSHRD=32 QY_L2_LATENCY=6 QY_LOADUSE_LAT=2 QY_BRRES=4 QY_LOOPBUF_BYTES=1024 QY_FETCHBYTES=128 QY_IBUF=96 QY_PFL1I=1
run b_idealpred openpif_cand_b QY_PRED_PATH=ideal
run b_rtlpred openpif_cand_b QY_PRED_PATH=f1 QY_PRED_HISTFIX=0 QY_PRED_TAGEPC=0 QY_PRED_T0ALWAYS=0 QY_PRED_TAGEFULL=0 QY_PRED_BTB2=0 QY_PRED_GHRSPEC=0
