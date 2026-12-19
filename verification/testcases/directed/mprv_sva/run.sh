#!/usr/bin/env bash
# mprv_sva 运行脚本：build + core harness 跑 mprv_sva.elf。
#
# 判据：result.json 的 status == "pass"（tohost == 1）。
# 用法: bash verification/testcases/directed/mprv_sva/run.sh
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
cd "$root" || exit 2

bash "$here/build.sh" || exit 2
build="${MPRV_SVA_BUILD:-$root/logs/mprv_sva/build}"
log="$root/logs/mprv_sva"
mkdir -p "$build" "$log"

rtl_extra=$(python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop \
              --out /tmp/mprv_sva_filelist.raw.f >/dev/null 2>&1 && \
            sed 's#^utils/synth/openpif_sram_model_stub.sv$#rtl/mem/openpif_sram_model.sv#' \
              /tmp/mprv_sva_filelist.raw.f | grep '^rtl/' | tr '\n' ' ')
[ -n "$rtl_extra" ] || { echo "error: gen_filelist 失败" >&2; exit 2; }

bash utils/run_core_rtl.sh \
    --elf "$here/mprv_sva.elf" --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
    --rtl-extra "$rtl_extra" --max-cycles 200000 --no-trace --jobs 8 \
    --log-dir "$log" --build-dir "$build" > "$log/runner.log" 2>&1
st=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["status"])' \
       "$log/result.json" 2>/dev/null || echo missing)
echo "mprv_sva: $st"
[ "$st" = "pass" ]
