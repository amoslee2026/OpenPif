#!/usr/bin/env bash
# verification/tb/unit/decode/run.sh — decode（D1/D2 译码块）单元回归
#
# 用法: bash verification/tb/unit/decode/run.sh [tb_name ...]
#   缺省跑 verification/tb/unit/decode 下全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/。
#   退出码 0 仅当所有 TB 打印 "TB <name>: PASS n, FAIL 0"。
#
# 两段语料：
#   directed_vectors.txt  —— 仓库内定向语料（RV64GC + Zb* + 全部 C.* + 非法编码）
#   build/crosscheck.txt  —— 由 gen_crosscheck.go 调用 models/model_v2/isa 的 Go ISS 译码器
#                            现生成；go 不可用时跳过（打印 SKIP 提示，不影响结论）。
#
# 依赖：verilator（>= 5.0，需 --binary 与 --timing）；go 可选。
# 默认 build/log 目录在设 WBS_LOG_ID 时加 -<id> 后缀（并行 agent 互不覆盖）。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
if [ -n "${WBS_LOG_ID:-}" ]; then
  ID_SUFFIX="-$(printf '%s' "$WBS_LOG_ID" | tr -c 'A-Za-z0-9._-' '-')"
else
  ID_SUFFIX=""
fi
BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX}"
RTL="${RTL_OVERRIDE:-$ROOT/rtl}"
JOBS=$(nproc 2>/dev/null || echo 2)

COMMON=(
  "$RTL/common/openpif_params_pkg.sv"
  "$RTL/common/openpif_types_pkg.sv"
)
DECODE=(
  "$RTL/decode/openpif_decode_pkg.sv"
  "$RTL/decode/openpif_dec_ilen.sv"
  "$RTL/decode/openpif_dec_lane.sv"
  "$RTL/decode/openpif_decode.sv"
)

if [ "$#" -gt 0 ]; then
  TBS=("$@")
else
  TBS=()
  for f in "$HERE"/tb_*.sv; do
    TBS+=("$(basename "$f" .sv)")
  done
fi

mkdir -p "$BUILD"

# ---- 交叉语料（Go ISS 为 oracle；可选）-----------------------------------
CROSS="$BUILD/crosscheck.txt"
if command -v go > /dev/null 2>&1; then
  if (cd "$HERE" && go run gen_crosscheck.go -out "$CROSS") > "$BUILD/gen_crosscheck.log" 2>&1; then
    echo "crosscheck: $CROSS ($(grep -c '^[0-9a-f]' "$CROSS" 2>/dev/null || echo 0) vectors)"
  else
    echo "WARN: gen_crosscheck failed (see $BUILD/gen_crosscheck.log); 仅跑定向语料"
  fi
else
  echo "SKIP crosscheck: go 不可用；仅跑定向语料"
fi

pass=0
fail=0
total_checks=0
declare -a FAILED

for tb in "${TBS[@]}"; do
  src="$HERE/$tb.sv"
  if [ ! -f "$src" ]; then
    echo "MISSING $tb"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  obj="$BUILD/$tb"
  log="$BUILD/$tb.log"
  mkdir -p "$obj"
  if ! verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-UNUSEDPARAM \
        -Wno-DECLFILENAME -Wno-TIMESCALEMOD --language 1800-2017 \
        --top-module "$tb" -Mdir "$obj" -o "$tb" \
        "${COMMON[@]}" "${DECODE[@]}" "$src" > "$log" 2>&1; then
    echo "BUILD-FAIL $tb (see $log)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  if ! timeout 300 "$obj/$tb" +directed="$HERE/directed_vectors.txt" \
        +cross="$CROSS" >> "$log" 2>&1; then
    echo "RUN-FAIL $tb (see $log)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  np=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\1/p' "$log" | tail -1)
  nf=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\2/p' "$log" | tail -1)
  if [ -z "$np" ] || [ -z "$nf" ]; then
    echo "NO-RESULT $tb (see $log)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  total_checks=$((total_checks + np + nf))
  echo "TB $tb: PASS $np, FAIL $nf"
  if [ "$nf" -ne 0 ]; then
    fail=$((fail + 1))
    FAILED+=("$tb")
  else
    pass=$((pass + 1))
  fi
done

echo "decode unit: pass=$pass fail=$fail checks=$total_checks"
if [ "$fail" -ne 0 ]; then
  printf 'failed: %s\n' "${FAILED[*]}"
  echo "RESULT: FAILURES"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
