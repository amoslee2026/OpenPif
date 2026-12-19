#!/usr/bin/env bash
# regress_legacy.sh — 旧定向语料（verification/testcases/legacy/directed）在 OPENPIF core harness 上的回归入口
#
# 用法:
#   bash utils/regress_legacy.sh                     # 全量：构建 + 运行 + 出报告
#   bash utils/regress_legacy.sh --list              # 列出用例（含 n/a 与原因）
#   bash utils/regress_legacy.sh --case m1_boot      # 只跑指定用例（可重复）
#   bash utils/regress_legacy.sh --group m1          # 只跑某一组（m1|m2|m3|m4|m5|m6|other|all）
#   bash utils/regress_legacy.sh --jobs 4 --vjobs 2 --max-cycles 400000
#   bash utils/regress_legacy.sh --rebuild           # 强制重新汇编全部 ELF
#   XINIT=1 bash utils/regress_legacy.sh --group m1   # I-120 档：本机 Verilator 用
#                                                     # 4 态 X 近似构建跑（--x-assign/
#                                                     # --x-initial unique）。不覆盖
#                                                     # logs/regress/latest（不是判据，
#                                                     # 只用来提前发现新的未复位 X）。
#
# 产物:
#   verification/testcases/legacy/build/<case>.elf                 # 重定向后的 ELF（不入库，可再生）
#   logs/regress/legacy_<UTC stamp>/cases/<case>/     # 每例 result.json / trace.log / sim.log
#   logs/regress/legacy_<UTC stamp>/regress.md
#   logs/regress/latest/regress.md                    # SC-1-01 判据读这一份（cases: N + 表）
#
# 退出码: 0 = 全绿（选中用例全 PASS，无 FAIL/BUILD-FAIL）；1 = 有失败；2 = 环境/参数错误。
#
# ---------------------------------------------------------------------------
# 重定向（retarget）规则：旧语料给旧核的 harness 写的（signature 0x8000_1000、
# tohost 0x8000_2000）。OPENPIF 的 sysmap 复位把 **0x8000_1000 这 4 KB 页**设成
# Device/NC（rtl/mmu/openpif_sysmap.sv，段 0），tohost 写必须落在这页才会到 AXI 被
# harness 看到；因此恢复时把两个地址**对调**：
#   signature 0x8000_1000 <-> tohost 0x8000_2000   （tohost 现在 = 0x8000_1000）
# 对调只改立即数、不改指令条数 ⇒ 代码布局/auipc 值不变，用例内嵌的 signature
# 校验和（CHECKSUM）仍然有效（m1_boot 实测 PASS）。除此之外只做了两处结构性搬移：
#   * m2_trap_su / m3_intr_redirect：陷阱向量表 0x8000_1800/1900/1A00 → 0x8000_2800/
#     2900/2A00 —— 0x8000_1xxx 现在是 Device 页（x=0，不可取指），向量表必须落到
#     DRAM（signature 页之后）。
#   * m1_fencei_single / m5_bpu：地址是用 lui/addiw 现算的，按同一规则改写立即数。
# 语料里 m5_coremark 的 crt0 也用 0x8000_2000 作 tohost，同一套 sed 规则已覆盖。
#
# 判据：result.json 的 .status == "pass"（= sim 命中 tohost 且 tohost == 1）。
#   旧核 harness 额外比对的 signature/expected.txt 在这里做不到：signature 页是
#   cacheable DRAM，写只落 L1D、不上 AXI，TB 的 +dump 看不到（实测 m1_boot 的
#   0x80002000 在 dump 里无行）。用例自身的自检（比较期望值后写 tohost）是主判据。
#   注意：语料目录里随备份带过来的 <case>.hex/.bin/.elf 是**旧核 + 旧地址**的产物，
#   已过时；本脚本只认 verification/testcases/legacy/build/<case>.elf（每次从 .S/gen.py 重生成）。
# ---------------------------------------------------------------------------
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
. utils/paths.sh

CORPUS=verification/testcases/legacy/directed
BUILDDIR=verification/testcases/legacy/build
DUT=verification/tb/core/openpif_core_dut_rtl.sv

JOBS=4
VJOBS=2
MAXC=400000
GROUP=all
MODE=run
WANT=()
REBUILD=0
INCLUDE_CLUSTER=0
ISS_TRIAGE=1
XINIT=${XINIT:-0}          # 1 = 4 态 X 近似构建（见 utils/run_core_rtl.sh --xinit）

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --list)       MODE=list ;;
        --case)       WANT+=("${2:?--case needs a value}"); shift ;;
        --group|--milestone) GROUP="${2:?}"; shift ;;
        --jobs)       JOBS="${2:?}"; shift ;;
        --vjobs)      VJOBS="${2:?}"; shift ;;
        --max-cycles) MAXC="${2:?}"; shift ;;
        --rebuild)    REBUILD=1 ;;
        --with-cluster) INCLUDE_CLUSTER=1 ;;
        --no-iss)     ISS_TRIAGE=0 ;;
        --xinit)      XINIT=1 ;;
        -h|--help)    usage; exit 0 ;;
        *) echo "[regress_legacy] 未知参数: $1" >&2; exit 2 ;;
    esac
    shift
done

[[ "$JOBS"  =~ ^[1-9][0-9]*$ ]] || { echo "[regress_legacy] --jobs 必须是正整数" >&2; exit 2; }
[[ "$VJOBS" =~ ^[1-9][0-9]*$ ]] || { echo "[regress_legacy] --vjobs 必须是正整数" >&2; exit 2; }
[[ "$MAXC"  =~ ^[1-9][0-9]*$ ]] || { echo "[regress_legacy] --max-cycles 必须是正整数" >&2; exit 2; }
case "$GROUP" in all|m1|m2|m3|m4|m5|m6|other) ;; *) echo "[regress_legacy] --group 只能是 all|m1..m6|other" >&2; exit 2 ;; esac
case "$XINIT" in 0|1) ;; *) echo "[regress_legacy] XINIT 只能是 0|1" >&2; exit 2 ;; esac
[ -d "$CORPUS" ] || { echo "[regress_legacy] 语料目录不存在: $CORPUS" >&2; exit 2; }

# ---- 工具链 -----------------------------------------------------------------
CC=""
if command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then
    CC=riscv64-unknown-elf-gcc
elif [ -x "$QY_TOOLCHAIN/bin/riscv64-unknown-elf-gcc" ]; then
    CC="$QY_TOOLCHAIN/bin/riscv64-unknown-elf-gcc"
fi
_compat="$(dirname "$QY_TOOLCHAIN")/compat/mpfr-4.2.1/lib"
if [ -d "$_compat" ]; then
    export LD_LIBRARY_PATH="$_compat${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

# ---- 用例分类 ---------------------------------------------------------------
# n/a 只认显式 allowlist（I-243）：`verification/testcases/legacy/na_allowlist.tsv`（case/reason/scope_ref）。
# 旧实现按“目录里没有 .S/gen.py”等模式判 n/a ⇒ 用例源码被删/改名会静默转绿。
NA_ALLOWLIST="$ROOT/verification/testcases/legacy/na_allowlist.tsv"
declare -A NA_REASON NA_SCOPE
if [ -f "$NA_ALLOWLIST" ]; then
    while IFS=$'\t' read -r _c _r _s; do
        case "$_c" in ''|case) continue ;; esac
        NA_REASON[$_c]="$_r"; NA_SCOPE[$_c]="$_s"
    done < "$NA_ALLOWLIST"
fi
na_allowed() { [ -n "${NA_REASON[$1]:-}" ]; }

# 打印：<kind>\t<group>\t<n/a 原因>；kind = gcc | gen | na
classify() {
    local c=$1 d="$CORPUS/$1" top="" g=other
    case "$c" in
        m1_*) g=m1 ;; m2_*) g=m2 ;; m3_*) g=m3 ;; m4_*) g=m4 ;; m5_*) g=m5 ;;
        m6_*) g=m6 ;;
    esac
    [ -f "$d/top" ] && top=$(head -1 "$d/top" 2>/dev/null | tr -d '[:space:]')

    # in-scope 可运行用例禁止转 n/a（I-243）：若该 case 有 .S/gen.py（即可运行），
    # 其 n/a 理由必须明确属“harness 能力外”（cluster / PIC / 模块级 / 非定向跑分），
    # 否则视为把可跑用例静默豁免 => 硬错。
    if na_allowed "$c" && { [ -f "$d/$c.S" ] || [ -f "$d/gen.py" ]; }; then
        case "${NA_REASON[$c]}" in
            *harness*|*TB*|*PIC*|*cluster*|*模块*|*CoreMark*) : ;;
            *)
                printf 'ERR\t%s\t可运行却被登记 n/a（理由须属 harness 能力外）：%s\n' "$c" "${NA_REASON[$c]}"; return ;;
        esac
    fi
    # m3_xt* 是 harness bug（另线修），不得进 allowlist。
    case "$c" in
        m3_xt|m3_xt_pair|m3_xt_sync)
            if na_allowed "$c"; then
                echo "[regress_legacy] error: '$c' 属 harness bug（应修 TB，不得 n/a，I-243）" >&2
                exit 2
            fi ;;
    esac

    # ① 显式 allowlist 优先（带 reason + scope 出处）
    if na_allowed "$c"; then
        printf 'na\t%s\t%s（%s）\n' "$g" "${NA_REASON[$c]}" "${NA_SCOPE[$c]}"
        return
    fi

    # ② allowlist 之外：只按“产物形态”判定可运行性；缺产物 => 硬错（不许静默 n/a）
    if [ -f "$d/$c.S" ]; then
        printf 'gcc\t%s\t\n' "$g"; return
    elif [ -f "$d/gen.py" ]; then
        printf 'gen\t%s\t\n' "$g"; return
    fi
    # 例外：cluster 用例在 --with-cluster 下仍按 top 判定可运行形态（沿用原规则，但只对
    # 已有 .S/gen.py 的用例生效；top 不是 core 的仍走 allowlist，此处不再兜底）。
    case "$top" in
        openpif_core|"") ;;
        *)
            printf 'ERR\t%s\t不在 na_allowlist.tsv 也不可运行（top=%s，缺 %s.S / gen.py）\n' "$c" "$top" "$c"; return ;;
    esac
    printf 'ERR\t%s\t缺 %s.S / gen.py 且未登记 n/a（I-243：禁止静默转 n/a）\n' "$c" "$c"; return
}

mapfile -t ALL_CASES < <(for d in "$CORPUS"/*/; do
                             c=$(basename "$d")
                             [ "$c" = common ] && continue
                             echo "$c"
                         done | sort)
[ ${#ALL_CASES[@]} -gt 0 ] || { echo "[regress_legacy] 语料为空: $CORPUS" >&2; exit 2; }

declare -A KIND GROUP_OF WHY NOTE
for c in "${ALL_CASES[@]}"; do
    IFS=$'\t' read -r k g w <<<"$(classify "$c")"
    if [ "$k" = ERR ]; then
        echo "[regress_legacy] error: 用例 '$c'：$w" >&2
        echo "[regress_legacy]        要豁免必须在 verification/testcases/legacy/na_allowlist.tsv 显式登记（case/reason/scope_ref）" >&2
        exit 2
    fi
    KIND[$c]=$k; GROUP_OF[$c]=$g; WHY[$c]=$w
    NOTE[$c]=""
    if [ -f "$CORPUS/$c/top" ] && [ "$(head -1 "$CORPUS/$c/top" 2>/dev/null | tr -d '[:space:]')" = openpif_cluster ]; then
        NOTE[$c]="单 hart 运行（原 cluster 用例）"
    fi
done

# ---- 选集 -------------------------------------------------------------------
SELECTED=()
NA_CASES=()
if [ ${#WANT[@]} -gt 0 ]; then
    for c in "${WANT[@]}"; do
        [ -n "${KIND[$c]:-}" ] || { echo "[regress_legacy] --case '$c' 不存在于 $CORPUS" >&2; exit 2; }
        [ "${KIND[$c]}" = na ] && { echo "[regress_legacy] error: --case '$c' 标为 n/a：${WHY[$c]}" >&2; exit 2; }
        SELECTED+=("$c")
    done
else
    for c in "${ALL_CASES[@]}"; do
        if [ "${KIND[$c]}" = na ]; then NA_CASES+=("$c"); continue; fi
        case "$GROUP" in
            all) SELECTED+=("$c") ;;
            *)   [ "${GROUP_OF[$c]}" = "$GROUP" ] && SELECTED+=("$c") ;;
        esac
    done
fi

if [ "$MODE" = list ]; then
    printf '%-22s %-5s %-4s %s\n' CASE GROUP KIND NOTE
    for c in "${ALL_CASES[@]}"; do
        case "$GROUP" in
            all) ;;
            *) [ "${GROUP_OF[$c]}" = "$GROUP" ] || continue ;;
        esac
        note="${WHY[$c]}"
        [ "${KIND[$c]}" = na ] && note="n/a — $note"
        [ -f "$CORPUS/$c/skip" ] && note="skip($(sed -n '1p' "$CORPUS/$c/skip")) $note"
        printf '%-22s %-5s %-4s %s\n' "$c" "${GROUP_OF[$c]}" "${KIND[$c]}" "$note"
    done
    echo
    echo "runnable=${#SELECTED[@]}  n/a=${#NA_CASES[@]}  total=${#ALL_CASES[@]}  group=$GROUP"
    exit 0
fi

[ ${#SELECTED[@]} -gt 0 ] || { echo "[regress_legacy] 选集为空（group=$GROUP）" >&2; exit 2; }

# ---- 构建 ELF ---------------------------------------------------------------
mkdir -p "$BUILDDIR"
# ELF 汇编目录同样可能被多个回归进程共用（并行 agent + 主 session）——flock 串行化。
exec 8>"$BUILDDIR/.lock"
flock 8
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
OUTDIR="logs/regress/legacy_$STAMP$([ "$XINIT" -eq 1 ] && echo _xinit)"
LATEST=logs/regress/latest
mkdir -p "$OUTDIR/cases" "$LATEST"

# build.sh 里的 -march/-mabi 是用例的真源（m1_boot 必须 rv64i：用 imac 汇编会压出
# RVC 指令改变代码布局，内嵌 CHECKSUM 的自检用例会假失败 —— 2026-11-21 实测）。
arch_abi() {
    local bs="$CORPUS/$1/build.sh" march="" mabi=""
    if [ -f "$bs" ]; then
        # 跳过注释行（m4_alu build.sh 注释里提过 -march=rv64gcv，不能当编译真源）
        march=$(sed -nE '/^[[:space:]]*#/!s/.*-march=([A-Za-z0-9_.]+).*/\1/p' "$bs" | head -1)
        mabi=$(sed -nE '/^[[:space:]]*#/!s/.*-mabi=([A-Za-z0-9_.]+).*/\1/p' "$bs" | head -1)
    fi
    # gen.py 用例没有 gcc 行；缺省给能覆盖全部旧语料的组合
    [ -n "$march" ] || march=rv64imac_zicsr_zifencei
    [ -n "$mabi" ]  || mabi=lp64
    printf '%s %s\n' "$march" "$mabi"
}

build_one() {
    local c=$1 kind=${KIND[$1]} d="$CORPUS/$1" out="$BUILDDIR/$1.elf" log="$OUTDIR/cases/$1.build.log"
    if [ "$kind" = gen ]; then
        if ! python3 "$d/gen.py" >"$log" 2>&1; then
            echo "BUILD-FAIL"
            return 1
        fi
        [ -f "$d/$c.elf" ] || { echo "BUILD-FAIL"; return 1; }
        cp -f "$d/$c.elf" "$out"
        echo "OK"
        return 0
    fi
    local march mabi ld="$d/link.ld"
    read -r march mabi < <(arch_abi "$c")
    [ -f "$ld" ] || ld="$CORPUS/common/link_legacy.ld"
    if ! "$CC" -march="$march" -mabi="$mabi" -nostdlib -nostartfiles -mno-relax \
            -Wl,--no-relax -T "$ld" -o "$out" "$d/$c.S" >"$log" 2>&1; then
        echo "BUILD-FAIL"
        return 1
    fi
    echo "OK"
    return 0
}

[ -n "$CC" ] || { echo "[regress_legacy] 找不到 riscv64-unknown-elf-gcc（QY_TOOLCHAIN=$QY_TOOLCHAIN）" >&2; exit 2; }

declare -A BUILD_STATUS=()
NBAD=0
for c in "${SELECTED[@]}"; do
    # 新鲜度判定：比较 .S/gen.py 与 build.sh（比较用例**目录** mtime 会漏掉「只改 .S」的情况）
    src_newest="$CORPUS/$c"
    for f in "$CORPUS/$c"/*.S "$CORPUS/$c"/*.s "$CORPUS/$c"/gen.py "$CORPUS/$c"/build.sh; do
        [ -f "$f" ] && [ "$f" -nt "$src_newest" ] && src_newest="$f"
    done
    if [ "$REBUILD" -eq 0 ] && [ -f "$BUILDDIR/$c.elf" ] && [ "$BUILDDIR/$c.elf" -nt "$src_newest" ] && [ "$BUILDDIR/$c.elf" -nt "$CORPUS/$c" ]; then
        BUILD_STATUS[$c]=OK
        continue
    fi
    st=$(build_one "$c")
    BUILD_STATUS[$c]=$st
    [ "$st" = OK ] || { NBAD=$((NBAD + 1)); echo "[regress_legacy] BUILD-FAIL $c（见 $OUTDIR/cases/$c.build.log）" >&2; }
done

RUNNABLE=()
for c in "${SELECTED[@]}"; do
    [ "${BUILD_STATUS[$c]}" = OK ] && RUNNABLE+=("$c")
done

# ---- 运行 -------------------------------------------------------------------
RTL_EXTRA="$(find rtl -name '*_pkg.sv' | sort | tr '\n' ' ') $(find rtl -name '*.sv' ! -name '*_pkg.sv' | sort | tr '\n' ' ')"

run_one() {
    local c=$1 rc=0 json
    json="$OUTDIR/cases/$c/result.json"
    bash utils/run_core_rtl.sh --dut-src "$DUT" --rtl-extra "$RTL_EXTRA" \
        --elf "$BUILDDIR/$c.elf" --jobs "$VJOBS" --max-cycles "$MAXC" \
        --log-dir "$OUTDIR/cases/$c" >"$OUTDIR/cases/$c.log" 2>&1 || rc=$?
    if [ ! -f "$json" ]; then
        # 没有 result.json = 仿真自己 abort（当前只有 TB 的死锁看门狗与 ASSERT 会这样）：
        # 把看门狗那行抠出来当证据，别让表里只剩一个 rc。
        local dl
        dl=$(sed -nE 's/.*DEADLOCK: (retired=[0-9]+ .*) ——.*/\1/p' "$OUTDIR/cases/$c.log" 2>/dev/null | head -1)
        printf '%s|ERROR|0|0|%s\n' "$c" "${dl:-no result.json (rc=$rc)}"
        return
    fi
    python3 - "$json" "$c" "$rc" <<'PY'
import json, sys
p, c, rc = sys.argv[1], sys.argv[2], sys.argv[3]
r = json.load(open(p))
st = "PASS" if r.get("status") == "pass" else "FAIL"
note = r.get("reason") or ""
if st == "FAIL" and note == "tohost":
    note = "tohost=%s" % r.get("tohost_hex")
if rc != "0" and st == "PASS":
    st, note = "FAIL", "runner rc=%s" % rc
print("%s|%s|%s|%s|%s" % (c, st, r.get("cycles", 0), r.get("retired", 0), note))
PY
}
export -f run_one
flock -u 8
exec 8>&-

export OUTDIR BUILDDIR DUT RTL_EXTRA MAXC VJOBS XINIT

# 只有「全量」轮才覆盖 logs/regress/latest/：--case/--group 是单例/分组取证，
# 覆盖 latest 会让 SC-1-01 读到一份 1 例的报告（2026-11-21 实测踩到）。
PUBLISH_LATEST=0
[ "$GROUP" = all ] && [ ${#WANT[@]} -eq 0 ] && [ "$XINIT" -eq 0 ] && PUBLISH_LATEST=1

RESULT_TSV="$OUTDIR/results.tsv"
: >"$RESULT_TSV"
if [ "$XINIT" -eq 1 ]; then
    echo "[regress_legacy] 模式: XINIT=1（4 态 X 近似：--x-assign/--x-initial unique；非判据，"
    echo "                          只用于提前发现新的未复位 X；报告落 $OUTDIR，不覆盖 latest）"
fi
if [ ${#RUNNABLE[@]} -gt 0 ]; then
    # 先串行热身一次，把 Verilator 构建目录（obj-<fp>）建好：并行波次里多个用例共享
    # 同一 fingerprint 的 obj 目录，同时构建会写坏 PCH/目标文件（旧仓 2026-11-13 实测）。
    echo "[regress_legacy] 预热构建（Verilator 模型，单例）…"
    bash utils/run_core_rtl.sh --dut-src "$DUT" --rtl-extra "$RTL_EXTRA" \
        --elf "$BUILDDIR/${RUNNABLE[0]}.elf" --jobs "$VJOBS" --max-cycles 2000 \
        --log-dir "$OUTDIR/warmup" >"$OUTDIR/warmup.log" 2>&1 || true
    printf '%s\n' "${RUNNABLE[@]}" | xargs -P "$JOBS" -I{} bash -c 'run_one "$@"' _ {} >>"$RESULT_TSV"
fi

# ---- ISS 交叉判定（分诊证据）-------------------------------------------------
# 对每个失败用例用参考模型（models/model_v2/cmd/iss）跑同一个 ELF：
#   ISS 通过而 RTL 失败 ⇒ 用例是可满足的，失败归 RTL 侧（强证据）；
#   ISS 也失败          ⇒ 两侧同缺口（新核未实现/用例期望不适用），归能力/用例侧；
#   RTL 通过而 ISS 失败  ⇒ ISS 缺口，RTL 的自检证据仍成立。
# 只是分诊参考，不改变 PASS/FAIL 判定（`--no-iss` 关闭）。
ISS_TSV="$OUTDIR/iss.tsv"
: >"$ISS_TSV"
if [ "$ISS_TRIAGE" -eq 1 ] && [ -d models/model_v2/cmd/iss ] && command -v go >/dev/null 2>&1; then
    echo "[regress_legacy] ISS 交叉判定（构建 models/model_v2/cmd/iss）…"
    ISS_BIN="$OUTDIR/iss"
    if ( cd models/model_v2 && go build -o "$ROOT/$ISS_BIN" ./cmd/iss ) >"$OUTDIR/iss.build.log" 2>&1; then
        iss_one() {
            local c=$1 out
            out=$(timeout 90 "$ISS_BIN" --elf "$BUILDDIR/$c.elf" --max-inst 300000 2>/dev/null)
            if [ -z "$out" ]; then printf '%s|TIMEOUT|%s\n' "$c" ""; return; fi
            printf '%s\n' "$out" | python3 -c "
import json, sys
c = sys.argv[1]
try:
    r = json.load(sys.stdin)
except Exception:
    print('%s|ERR|' % c); raise SystemExit
print('%s|%s|%s' % (c, 'PASS' if r.get('tohost_pass') else 'FAIL', r.get('stopped', '')))
" "$c"
        }
        export -f iss_one
        export ISS_BIN BUILDDIR
        printf '%s\n' "${RUNNABLE[@]}" | xargs -P "$JOBS" -I{} bash -c 'iss_one "$@"' _ {} >>"$ISS_TSV"
    else
        echo "[regress_legacy] warn: ISS 构建失败，跳过交叉判定（$OUTDIR/iss.build.log）" >&2
    fi
fi

# ---- 汇总 -------------------------------------------------------------------
NOTES_TSV="$OUTDIR/notes.tsv"
: >"$NOTES_TSV"
for c in "${SELECTED[@]}"; do printf '%s\t%s\n' "$c" "${NOTE[$c]}" >>"$NOTES_TSV"; done

python3 - "$RESULT_TSV" "$OUTDIR" "$LATEST" "$STAMP" "${#SELECTED[@]}" "$NBAD" "$NOTES_TSV" "$ISS_TSV" "$PUBLISH_LATEST" <<'PY'
import json, os, sys, collections

tsv, outdir, latest, stamp, nsel, nbad, notes_tsv, iss_tsv, publish = sys.argv[1:10]
iss = {}
if os.path.exists(iss_tsv):
    for line in open(iss_tsv):
        parts = line.strip().split("|")
        if len(parts) >= 2:
            iss[parts[0]] = (parts[1], parts[2] if len(parts) > 2 else "")
static = {}
for line in open(notes_tsv):
    c, _, n = line.rstrip("\n").partition("\t")
    if n:
        static[c] = n
rows = {}
for line in open(tsv):
    line = line.strip()
    if not line:
        continue
    c, st, cyc, ret, note = (line.split("|") + ["", "", "", "", ""])[:5]
    n0 = static.get(c, "")
    rows[c] = (st, cyc, ret, ("%s %s" % (n0, note)).strip())

# n/a 清单从 --list 的同一分类逻辑重算不方便，这里由调用方在报告末尾追加
order = ["m1", "m2", "m3", "m4", "m5", "m6", "other"]
def group(c):
    for g in order[:-1]:
        if c.startswith(g + "_"):
            return g
    return "other"

cases = sorted(rows)
byg = collections.Counter(group(c) for c in cases)
passed = [c for c in cases if rows[c][0] == "PASS"]
failed = [c for c in cases if rows[c][0] != "PASS"]

lines = []
lines.append("# directed 回归（legacy 语料 @ OPENPIF core harness）%s" % stamp)
lines.append("")
lines.append("- 入口：`bash utils/regress_legacy.sh`（语料 `verification/testcases/legacy/directed`，")
lines.append("  构建产物 `verification/testcases/legacy/build/<case>.elf`）")
lines.append("- 仿真：Verilator（本机），DUT `verification/tb/core/openpif_core_dut_rtl.sv`，**core 级**（单 hart）")
lines.append("- 判据：`result.json.status == pass`（命中 tohost 且 `tohost == 1`；用例内嵌自检失配时")
lines.append("  程序写 `(1<<16)|code` 并自旋 ⇒ 判 FAIL）")
lines.append("- 重定向：signature/tohost 地址对调（tohost=0x8000_1000，signature=0x8000_2000），")
lines.append("  详见脚本头注释；陷阱向量表搬到 0x8000_28xx（0x8000_1xxx 是 Device 页）")
lines.append("")
lines.append("cases: %d" % len(cases))
lines.append("")
lines.append("- 结果：PASS %d / FAIL %d（构建失败 %s）" % (len(passed), len(failed), nbad))
lines.append("- 分组：" + " / ".join("%s %d" % (g, byg[g]) for g in order if byg[g]))
lines.append("")
lines.append("| case | group | status | cycles | retired | note |")
lines.append("|---|---|---|---|---|---|")
for c in cases:
    st, cyc, ret, note = rows[c]
    lines.append("| %s | %s | %s | %s | %s | %s |" % (c, group(c), st, cyc, ret, note))
lines.append("")
lines.append("合计：%d/%d PASS" % (len(passed), len(cases)))
lines.append("")

def blame(c):
    """把 RTL 结果与 ISS 交叉判定翻译成归因（分诊用，不改变 status）。"""
    st = rows[c][0]
    iv = iss.get(c, ("", ""))
    ist = iv[0]
    if st == "PASS" and ist == "FAIL":
        return "RTL 通过 / ISS 失败", "ISS 缺口（RTL 自检已过；ISS 参考模型不覆盖该路径）"
    if st != "PASS":
        if ist == "PASS":
            return "RTL", "同一 ELF 在 ISS 上 tohost_pass=true ⇒ 用例可满足，失败在 RTL 侧"
        if ist == "FAIL":
            return "RTL+ISS 同失败", "两侧都到不了 tohost=1（新核能力缺口 / 用例期望不适用）"
        return "未判", "ISS 未运行（不适用或构建失败）"
    return "-", "-"

susp = [c for c in cases if rows[c][0] != "PASS" or iss.get(c, ("",))[0] == "FAIL"]
if susp:
    lines.append("## 分诊（失败 + ISS 交叉判定）")
    lines.append("")
    lines.append("| case | group | status | ISS | 归因 | 证据 |")
    lines.append("|---|---|---|---|---|---|")
    for c in susp:
        st, cyc, ret, note = rows[c]
        owner, why = blame(c)
        lines.append("| %s | %s | %s | %s | %s | %s；`%s/cases/%s.log`%s |" % (
            c, group(c), st, iss.get(c, ("n/a",))[0], owner, why, outdir, c,
            ("；" + note) if note else ""))
    lines.append("")
lines.append("")

os.makedirs(outdir, exist_ok=True)
os.makedirs(latest, exist_ok=True)
txt = "\n".join(lines) + "\n"
open(os.path.join(outdir, "regress.md"), "w").write(txt)
if publish == "1":
    open(os.path.join(latest, "regress.md"), "w").write(txt)
json.dump({"cases": len(cases), "pass": len(passed), "fail": len(failed),
           "groups": dict(byg), "failed": failed,
           "results": {c: {"status": rows[c][0], "cycles": rows[c][1],
                           "retired": rows[c][2], "note": rows[c][3]} for c in cases}},
          open(os.path.join(outdir, "regress.json"), "w"), indent=2)
print("[regress_legacy] report: %s/regress.md（%s）" % (outdir,
      "latest 同步" if publish == "1" else "部分轮，不覆盖 latest"))
print("[regress_legacy] cases=%d PASS=%d FAIL=%d" % (len(cases), len(passed), len(failed)))
for c in failed:
    print("[regress_legacy]   FAIL %-22s %s" % (c, rows[c][3]))
sys.exit(0 if not failed and int(nbad) == 0 else 1)
PY
rc=$?

# n/a 附录（只写进本轮的 regress.md，latest 也带上，避免"消失的用例"）
if [ ${#NA_CASES[@]} -gt 0 ]; then
    {
        echo "## n/a（不适用，未计入 cases）"
        echo ""
        echo "| case | group | 原因 |"
        echo "|---|---|---|"
        for c in "${NA_CASES[@]}"; do
            echo "| $c | ${GROUP_OF[$c]} | ${WHY[$c]} |"
        done
        echo ""
    } >>"$OUTDIR/regress.md"
    [ "$PUBLISH_LATEST" -eq 1 ] && cp -f "$OUTDIR/regress.md" "$LATEST/regress.md"
fi

exit $rc
