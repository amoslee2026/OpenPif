#!/usr/bin/env bash
# run.sh — SO_FASTPATH（STORE_ORDER 保守门 → I1 精确别名判定）对抗 A/B
#
# 用法：
#   bash verification/testcases/directed/so_fastpath/run.sh [OUT_DIR]
#   VAR_ONLY=0,8 bash .../run.sh          # 只跑指定变体
#
# 两棵树（同树，RTL 只差编译定义）：
#   base = 默认构建
#   fast = `QY_RTL_DEFINES=-DQY_SO_FASTPATH`
#
# 2026-12-07 修订：`openpif_params_pkg.sv:168-175` 两个分支都已是 `SO_FASTPATH=1'b1`
# （“PerfNext-20261129：默认翻 1”），base 与 fast 编出来是**同一份 RTL**。原来
# “base 必须 rel_items==0（旧保守门挡住）、fast 才放行”的 A/B 判据在新默认下
# **不可观测**（旧写法会把它判成红）。现在判据 = “值正确 + 别名必须挡住 + 如实记录
# 两档计数”，不再要求两树可分；两树逐项同值时打一行 NOTE。
#
# 判据（每条都写死在下面，红/绿含义见 so_fastpath.S 头注释）：
#   1) 值正确：两棵树 tohost 都必须 = 0x5A5A。
#   2) 别名变体（VAR 0..7）：两棵树 `[soface] rel_items == 0`（保守门或 I1 精确判定都
#      不得放行“更老且区间相交”的 store），且至少一棵树 `alias_blk > 0`（证明精确判定
#      在工作，而不是靠 st_fwd 兜）。
#   3) 不重叠变体（VAR 8）：**只记录**两树的 rel_items，不要求 base 为 0；只要求至少
#      一棵树 `rel_items > 0`（精确放行路径存在）。
#   4) 每个变体打一行 base/fast 的实际 rel/alias，供人工比对两档。
# 退出码：0 = 全部符合；1 = 有变体不符；2 = 环境/构建错误。
set -uo pipefail
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
root="$(cd "$here/../../../../" && pwd)"
. "$root/utils/paths.sh"
cd "$root" || exit 2

TC=${QY_TOOLCHAIN}/bin/riscv64-unknown-elf-gcc
OUT=${1:-${OUT_DIR:-$QY_TMP/so_fastpath}}
VAR_ONLY=${VAR_ONLY:-0,1,2,3,4,5,6,7,8}
mkdir -p "$OUT"

FL="$OUT/filelist.raw.f"
python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop --out "$FL" >/dev/null 2>&1 \
  || { echo "RTL filelist 生成失败" >&2; exit 2; }
RL=$(sed 's#^utils/synth/openpif_sram_model_stub.sv$#rtl/mem/openpif_sram_model.sv#' "$FL" \
     | rg '^rtl/' | tr '\n' ' ')
[ -n "$RL" ] || { echo "RTL filelist 为空" >&2; exit 2; }

# 取 `[soface]` 一行里的字段（缺失算 -1，绝不当 0 蒙混）
sf_field() {  # sf_field <sim.log> <字段名>
  local v
  v=$(rg -o "\\[soface\\].*" "$1" 2>/dev/null | tail -1 | rg -o " $2=[0-9]+" | head -1 | cut -d= -f2)
  echo "${v:--1}"
}

rc=0
pass=0; fail=0
same_trees=1
for v in ${VAR_ONLY//,/ }; do
  elf="$OUT/v$v.elf"
  "$TC" -march=rv64imac_zicsr -mabi=lp64 -nostdlib -nostartfiles -DVAR=$v \
      -T "$here/link.ld" -o "$elf" "$here/so_fastpath.S" \
      || { echo "BUILD FAIL v$v" >&2; exit 2; }
  RB=-2; AB=-2; TB=none; RF=-2; AF=-2; TF=none
  for tree in base fast; do
    logd="$OUT/log-v$v-$tree"
    defs=""
    [ "$tree" = fast ] && defs="-DQY_SO_FASTPATH"
    QY_RTL_DEFINES="$defs" bash utils/run_core_rtl.sh --elf "$elf" \
        --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$RL" \
        --max-cycles 200000 --plusarg +tohost=0x80001000 --plusarg +tohost_expect=23130 \
        --plusarg +soface --no-trace \
        --log-dir "$logd" > "$logd.run.log" 2>&1
    th=$(jq -r '.tohost // "none"' "$logd/result.json" 2>/dev/null)
    rel=$(sf_field "$logd/sim.log" rel_items)
    ablk=$(sf_field "$logd/sim.log" alias_blk)
    if [ "$tree" = base ]; then RB=$rel; AB=$ablk; TB=$th; else RF=$rel; AF=$ablk; TF=$th; fi
  done

  # 两树逐项同值 ⇒ 本次构建里 A/B 已不可分（默认 SO_FASTPATH=1）
  [ "$RB|$AB" = "$RF|$AF" ] || same_trees=0

  verdict=""
  if [ "$TB" != "23130" ] || [ "$TF" != "23130" ]; then
    verdict="FAIL(tohost base=$TB fast=$TF 期望 0x5A5A=23130)"
  elif [ "$RB" -lt 0 ] || [ "$RF" -lt 0 ] || [ "$AB" -lt 0 ] || [ "$AF" -lt 0 ]; then
    verdict="FAIL(缺 [soface] 行：base rel=$RB alias=$AB fast rel=$RF alias=$AF；没编进探针？)"
  elif [ "$v" -le 7 ]; then
    # 别名变体：两树都不许放行，且至少一树有精确阻挡计数
    if [ "$RB" -ne 0 ] || [ "$RF" -ne 0 ]; then
      verdict="FAIL(别名变体被放行 rel base=$RB fast=$RF)"
    elif [ "$AB" -le 0 ] && [ "$AF" -le 0 ]; then
      verdict="FAIL(alias_blk 两树都 0：别名没被精确判定挡住)"
    else
      verdict="PASS"
    fi
  else
    # VAR 8：只要求精确放行路径存在，如实记录两档
    if [ "$RB" -gt 0 ] || [ "$RF" -gt 0 ]; then
      verdict="PASS(放行计数 base=$RB fast=$RF；按记录、不要求 base 为 0)"
    else
      verdict="FAIL(两树都未放行 rel=0：精确放行路径不可观测)"
    fi
  fi
  case "$verdict" in
    PASS*) pass=$((pass+1)) ;;
    *)     fail=$((fail+1)); rc=1 ;;
  esac
  printf 'VAR=%s base[rel=%s alias=%s tohost=%s] fast[rel=%s alias=%s tohost=%s]  %s\n' \
         "$v" "$RB" "$AB" "$TB" "$RF" "$AF" "$TF" "$verdict"
done
[ "$same_trees" = 1 ] && echo "NOTE: 两档逐项同值 ⇒ 本树 base 与 -DQY_SO_FASTPATH 等价（默认已翻 1，A/B 不可分）"
echo "SO_FASTPATH: PASS=$pass FAIL=$fail"
exit $rc
