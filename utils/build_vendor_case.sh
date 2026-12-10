#!/usr/bin/env bash
# build_vendor_case.sh — 定向用例「官方口径」构建（crt0_hp.s + linker_hp.lcf）
#
# 为什么用官方启动/链接而不是每例自带 link.ld：
#   · PASS/FAIL 判据与 vendor19 逐字相同（crt0 __exit/__fail magic）；
#   · 地址图（0x8000_0000 镜像 / 0x8000_f000 tohost / PMP 全放行 / sysmap 低窗 /
#     CUSTISAEE+MM）只有一份真源，避免每例复制 link.ld 造成漂移。
#
# 用法:
#   bash utils/build_vendor_case.sh --src <case>.s --out <build-dir> [--name <case>]
#        [--march "<override>"] [--inc <dir>]...
# 产物: <out>/<name>.elf（并同目录留 .o/.log）；stdout 打印 ELF 绝对路径。
# 退出码: 0 = ELF 生成；3 = 工具链/厂商 tests/lib 缺失；4 = 编译/链接失败。
set -uo pipefail
SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
. utils/paths.sh 2>/dev/null || true

SRC=""; OUT=""; NAME=""; MARCH_OVERRIDE=""; INCS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --src) SRC=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --name) NAME=$2; shift 2 ;;
        --march) MARCH_OVERRIDE=$2; shift 2 ;;
        --inc) INCS+=(-I "$2"); shift 2 ;;
        -h|--help) sed -n '2,15p' "$SELF"; exit 0 ;;
        *) echo "usage: $0 --src X.s --out DIR [--name N] [--march M] [--inc DIR]" >&2; exit 2 ;;
    esac
done
[ -n "$SRC" ] && [ -n "$OUT" ] || { echo "usage: $0 --src X.s --out DIR" >&2; exit 2; }
SRC=$(readlink -f "$SRC") || exit 2
if [ -z "$NAME" ]; then NAME=$(basename "$SRC"); NAME=${NAME%.*}; fi

TC=${QY_TOOLCHAIN:-}
[ -n "$TC" ] || { echo "QY_TOOLCHAIN 未设置（source utils/paths.sh）" >&2; exit 3; }
GCC=$TC/bin/riscv64-unknown-elf-gcc
LD=$TC/bin/riscv64-unknown-elf-ld
[ -x "$GCC" ] && [ -x "$LD" ] || { echo "toolchain not found: $GCC" >&2; exit 3; }

CRT0=verification/tb/vendor/crt0_hp.s
LCF=verification/tb/vendor/linker_hp.lcf
VENDOR=$ROOT/vendor_tb
LIB=$VENDOR/tests/lib
if [ ! -d "$LIB" ]; then
    _main_wt=$(git -C "$ROOT" worktree list --porcelain 2>/dev/null | awk 'NR==1{sub(/^worktree +/,""); print}')
    [ -n "${_main_wt:-}" ] && [ -d "$_main_wt/vendor_tb/tests/lib" ] && LIB=$_main_wt/vendor_tb/tests/lib
fi
[ -d "$LIB" ] || { echo "找不到厂商 tests/lib（crt0_hp.s 的 #include 依赖）" >&2; exit 3; }

# 与 utils/run_vendor_ext.sh 的 xthead profile 同源（能汇编 th.*/sync/CMO/zicbom）。
MARCH=${MARCH_OVERRIDE:-"-mno-ldi -mno-ldd -mno-ldr -mno-condmv -mno-ext -mno-rev -mno-mula \
 -mno-addsl -mno-addsluw -mno-srri -mno-srriw -mno-ipush -mno-fldr -mno-fclass \
 -mno-fmvhw32 -march=rv64imafdcv_zicbom_zicbop_zicboz_zicond1p0_zihintntl0p2_zihintpause_zawrs_zfa0p1_zfbfmin0p8_zfh_zca_zcd_zba_zbb_zbc_zbs_zvfbfmin0p8_zvfbfwma0p8_svinval_svpbmt_xtheadc_xtheadvdot -mabi=lp64d -mcmodel=medany"}

mkdir -p "$OUT" || exit 2
OUT=$(readlink -f "$OUT")
LOG=$OUT/build-$NAME.log
{
    echo "== $GCC -c $CRT0"
    $GCC $MARCH -O2 -I "$LIB" "${INCS[@]}" -c "$CRT0" -o "$OUT/crt0.o" &&
    echo "== $GCC -c $SRC"
    $GCC $MARCH -O2 -I "$LIB" "${INCS[@]}" -c "$SRC" -o "$OUT/$NAME.o" &&
    echo "== link $NAME.elf"
    ( cd "$OUT" && $LD -T "$ROOT/$LCF" crt0.o "$NAME.o" -o "$NAME.elf" )
} > "$LOG" 2>&1 || { echo "error: 构建失败（$LOG）" >&2; exit 4; }
printf '%s\n' "$OUT/$NAME.elf"
