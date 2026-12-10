#!/usr/bin/env bash
# gen_relink4k.sh — 生成"4 KB 洞"布局的 ACT4 语料（OPENPIF RTL 用）。
#
# 背景：DUT 的 sysmap 段 0 把 0x8000_1000 这 4 KB 硬定为 IO/uncached（tohost 页），
# 而 ACT 默认把 `.text.rvtest` 紧接 `.text.init` 放在 0x8000_1000 ⇒ 测试代码本体落在
# IO 页：自改码（fence.i 用例写 0x8000_1080）与签名区读写全走 NC，实测
# Zifencei-fence.i-00 报 x17=4 / 期望 8。用同目录 link.rvtest4k.ld 重链后该例 PASS。
# 详见 verification/testcases/riscv/act4/README.md。
#
# 做法（不碰 tracked 配置）：把本仓的 ACT 配置目录临时换成 link.rvtest4k.ld，
# 用私有 ACT 仓副本在容器里生成，结束后无条件还原 tracked link.ld。
#
# 产物：$ELF_OUT（默认 logs/act/work/act-elfs4k），供 run_rtl.sh 默认使用。
#
# 用法:
#   bash verification/testcases/riscv/act4/gen_relink4k.sh                 # 全量（I,M,A,C,Zba…Sv,Svade,Svbare,PMP）
#   ACT_EXTENSIONS=I,M bash verification/testcases/riscv/act4/gen_relink4k.sh
#   ELF_OUT=/tmp/elfs4k ACT_JOBS=48 bash verification/testcases/riscv/act4/gen_relink4k.sh
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
cd "$ROOT" || exit 2
. utils/paths.sh

LINK="$HERE/link.rvtest4k.ld"
CFG_DIR="$ROOT/config/act/cores/openpif/openpif"
LINK_DST="$CFG_DIR/link.ld"
ELF_OUT=${ELF_OUT:-$ROOT/logs/act/work/act-elfs4k}
ACT_REPO_PRIV=${ACT_REPO_PRIV:-$ROOT/temp/actrepo_relink}
EXT=${ACT_EXTENSIONS:-}

[ -f "$LINK" ] || { echo "[relink4k] 缺 $LINK" >&2; exit 2; }
[ -f "$LINK_DST" ] || { echo "[relink4k] 缺 tracked $LINK_DST" >&2; exit 2; }
command -v podman >/dev/null || { echo "[relink4k] podman 不可用" >&2; exit 2; }

# 私有 ACT 仓副本：避免动共享的 work/ 与 elfs/（其它 agent 可能正在跑）
if [ ! -d "$ACT_REPO_PRIV/framework" ]; then
  echo "[relink4k] 建私有 ACT 仓副本 $ACT_REPO_PRIV"
  mkdir -p "$ACT_REPO_PRIV"
  rsync -a --exclude=.git --exclude=work "$QY_ACT_REPO/" "$ACT_REPO_PRIV/" || exit 2
fi

BAK=$(mktemp -t linkld.XXXXXX)
cp "$LINK_DST" "$BAK" || exit 2
trap 'cp "$BAK" "$LINK_DST" && echo "[relink4k] tracked link.ld 已还原"' EXIT

cp "$LINK" "$LINK_DST" || exit 2
echo "[relink4k] 已装入 link.rvtest4k.ld（.text.rvtest 从 0x8000_2000 起）"

ACT_REPO="$ACT_REPO_PRIV" ELF_OUT="$ELF_OUT" ACT_JOBS="${ACT_JOBS:-32}" \
  env ${EXT:+ACT_EXTENSIONS="$EXT"} \
  bash utils/act_generate.sh

rc=$?
n=$(find "$ELF_OUT" -name '*.elf' 2>/dev/null | wc -l)
echo "[relink4k] $ELF_OUT: $n ELF"
exit "$rc"
