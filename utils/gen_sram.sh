#!/usr/bin/env bash
# gen_sram.sh — 按 rtl/mem/sram_inventory.json 生成 SRAM 双视图与文件清单
#   用法: bash utils/gen_sram.sh [--check|--list]
#   生成: rtl/mem/openpif_sram_model.sv（sim）、openpif_sram_bb.sv（synth）、
#         rtl/mem/openpif_sram_<array>{,_bb}.sv、rtl/mem/filelists/{sim,synth}.f
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 utils/gen_sram.py "$@"
