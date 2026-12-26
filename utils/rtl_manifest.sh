#!/usr/bin/env bash
# rtl_manifest.sh — 生成 RTL 模块/实例/端口清单（spec/design/rtl_hierarchy.json）
#
# 用法:
#   bash utils/rtl_manifest.sh                       # 默认 rtl/**/*.sv → spec/design/rtl_hierarchy.json
#   bash utils/rtl_manifest.sh --files 'verification/tb/timing/*.sv'   # 探针/测试 → logs/manifest/latest/rtl_hierarchy.json（子代理：logs/manifest/<scope>/rtl_hierarchy-<id>.json）
#   bash utils/rtl_manifest.sh --files rtl/mem --out spec/design/rtl_hierarchy.json
#
# 实现见 utils/gen_rtl_manifest.py（verilator AST → JSON；优先 --xml-only，
# Verilator ≥5 不支持时自动回退 --json-only）。退出码 0 = 清单已写出。
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 utils/gen_rtl_manifest.py "$@"
