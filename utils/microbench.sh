#!/usr/bin/env bash
# microbench.sh — 能力微基准一键跑：把"CoreMark 5.65 vs 手册 7.0"的缺口归因到
#                 「实现 bug」还是「微架构选择」，而不是靠猜。
#
# 做什么
#   1) 编译 verification/testcases/directed/microbench/src/<K>_*.S（同一份源码，-DREP=<规模>）；
#   2) 每个 kernel 跑 3 个规模点（真核 Verilator，utils/run_core_rtl.sh）；
#   3) 用三点斜率消掉常数开销，得 cyc/op、instr/op、IPC，与**设计意图**逐项对比，
#      偏差 >20%（或越过各自的 SUSPECT 边界）标 SUSPECT；
#   4) 顺带把 kernel 内 `mcycle/minstret/mhpmcounter3..10` 快照经 UART 打成一行
#      （落在 result.json 的 "uart"），给出同轮的 PMU 事件率，供根因定位
#      （误预测 / L1D 命中延迟 / load-use / 无发射归因）。
#
# 判据表（结构上限 → SUSPECT 边界；细节与依据见本文件 §SPEC / README）
#   A  独立 ALU      cyc/add   0.333（ALU 3 发口，IPC 3）       OK≤0.36  SUSPECT>0.40
#   B  依赖 ALU      cyc/add   1.00（ALU 延迟 1 + 前递）        OK≤1.05  SUSPECT>1.20
#   C  独立 load     cyc/ld    0.50（文档 2 load/拍）           OK≤0.55  SUSPECT>0.60
#   C2 独立 load     cyc/ld    同 C（同 16 B 窗口对照）         同上
#   D  依赖 load     cyc/ld    3.00（文档命中 3 拍）             OK≤3.15  SUSPECT>3.60
#   E  taken 密集    cyc/分支  1.67（5 ALU/迭代的下限）          OK≤2.40  SUSPECT>7.00（IPC<1）
#   E2 taken 稀疏    cyc/分支  4.33（13 ALU 下限）               OK≤5.00  SUSPECT>7.00
#   F  not-taken     cyc/单元  1.04（24 ALU + 8 beq）            OK≤1.35  SUSPECT>1.60
#   G  call/ret 密   cyc/pair  1.00（RAS 命中 2–4）              OK≤4.00  SUSPECT>10
#   G2 call/jal 密   cyc/pair  同 G（不经 RAS 的对照）
#   G4 call/ret 疏   cyc/pair  4.33（13 ALU 下限）               OK≤5.50  SUSPECT>8.00
#   G5 call 后向     cyc/pair  同 G4（方向对照）
#   M  1:1 ld:st     cyc/mem   0.50（文档 2 mem/拍）             OK≤0.55  SUSPECT>1.00
#   M2 1:1 异行      cyc/mem   同 M（行局部性对照）
#   M3 3.6:1 ld:st   cyc/mem   1.11（端口模型 max(ld/1, st/0.25)/18）
#   S  纯 store      cyc/st    1.00（文档 1 store/拍）           OK≤1.05  SUSPECT>1.20
#   S2 store 跨行    cyc/st    同 S（行局部性对照）
#   S3 store 异址    cyc/st    同 S（WAW 对照）
#   N  mac 累加链    cyc/mac   1.00（G-ISA-XA-2：累加相关 1 拍）  OK≤1.10  SUSPECT>1.50
#   N2 mac 无依赖    cyc/mac   1.00（P4 单口，N 的对照）          同上
#   O  空循环        ——        标定用（报告每迭代循环开销）
#
# 用法:
#   bash utils/microbench.sh                       # 全部 kernel × 3 规模
#   bash utils/microbench.sh --quick               # 只跑最大的 2 个规模（冒烟/快速判读）
#   bash utils/microbench.sh --kernels "A B D G"   # 只跑子集
#   bash utils/microbench.sh --no-build            # 复用已有 ELF
#   bash utils/microbench.sh --probe               # 最大规模那轮加 +wh +wh2 +fe3 +lu
#   bash utils/microbench.sh --out DIR --jobs 48 --threads 8
#   RISCV_TC=/path/to/vendor-a bash utils/microbench.sh
#
# 产物（默认 logs/perf/microbench/<UTC>/）:
#   build/<K>_<REP>.elf        每个规模点的 ELF（不入库）
#   run/<K>_<REP>/result.json  真核仿真结果（cycles/retired/status/uart 快照）
#   microbench.csv             表格数据；microbench.txt 判定表
#
# 退出码: 0 = 全部 OK/WARN；1 = 有 SUSPECT 或有运行 FAIL；2 = 用法/环境错误。
#
# 口径提醒（本单 hard-won）：
#   * **不要**用 `[cat] ret_tgt` / `bpu_e1_meta[].pred_target` 判断"ret 目标对错"：
#     该字段是 F3 定案目标，与 F1 单值比较 100% 不等是统计假象（spec/ip/pmu.md §4.4，
#     I-182/I-187）。ret 是否被预测**只能看代价**（G vs G2 的 cyc/pair 差）。
#   * 报告里每项都标"证据来源"：拍数斜率（result.json）/ PMU 事件 / TB 探针。
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

MB_DIR="$ROOT/verification/testcases/directed/microbench"
SRC_DIR="$MB_DIR/src"
LD_SCRIPT="$MB_DIR/link.ld"

JOBS=${MB_JOBS:-48}
THREADS=${MB_THREADS:-8}
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
OUT=""
KERNELS="A B C C2 D E E2 F G G2 G4 G5 M M2 M3 S S2 S3 O"
QUICK=0
NO_BUILD=0
PROBE=0
MAXC=${MB_MAX_CYCLES:-4000000}

usage() { sed -n '2,/^set -uo/{/^set -uo/d;s/^# \{0,1\}//;p}' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --kernels)  KERNELS="${2:?}"; shift 2 ;;
    --out)      OUT="${2:?}"; shift 2 ;;
    --jobs)     JOBS="${2:?}"; shift 2 ;;
    --threads)  THREADS="${2:?}"; shift 2 ;;
    --max-cycles) MAXC="${2:?}"; shift 2 ;;
    --quick)    QUICK=1; shift ;;
    --no-build) NO_BUILD=1; shift ;;
    --probe)    PROBE=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -n "$OUT" ] || OUT=$ROOT/logs/perf/microbench/$STAMP
mkdir -p "$OUT/build" "$OUT/run" || exit 2

# ---- 工具链 ----------------------------------------------------------------
TC=${RISCV_TC:-${HOME}/thead/refs_tools/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V2.8.1}
CC="$TC/bin/riscv64-unknown-elf-gcc"
if [ ! -x "$CC" ]; then
  command -v riscv64-unknown-elf-gcc >/dev/null && CC=riscv64-unknown-elf-gcc
fi
[ -x "$CC" ] || { echo "[mb] 找不到 RISC-V GCC（用 RISCV_TC 指定厂商/xpack 工具链）" >&2; exit 2; }
if [ -d "$TC/libexec" ]; then
  export LD_LIBRARY_PATH="$TC/libexec:$TC/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

# ---- kernel 表 -------------------------------------------------------------
declare -A SRC=(
  [A]=A_indep_alu.S  [B]=B_dep_alu.S    [C]=C_indep_load.S [D]=D_dep_load.S
  [E]=E_taken_br.S   [F]=F_nottaken_br.S [G]=G_call_ret.S   [G2]=G2_call_jal.S
  [C2]=C2_indep_load16.S [E2]=E2_taken_br14.S [G4]=G4_call_ret_sparse.S
  [G5]=G5_call_ret_back.S [M]=M_mixed_ldst.S [M2]=M2_mixed_ldst_far.S
  [S]=S_store.S [S2]=S2_store_lines.S [S3]=S3_store_distinct.S
  [M3]=M3_mixed_ldst_36.S
  [N]=N_mac_acc.S    [N2]=N2_mac_indep.S
  [O]=O_loop.S )
# 规模点：REP = 外层迭代次数。仿真约 1 ms/cycle（8 线程），故最大点控制 <1e5 拍。
declare -A REPS=(
  [A]="400 2000 8000"   [B]="100 400 1600"    [C]="300 1500 6000"   [D]="50 200 800"
  [E]="2000 12000 64000" [F]="300 1500 6000"  [G]="200 1000 4000"   [G2]="200 1000 4000"
  [C2]="300 1500 6000"  [E2]="1000 6000 32000"  [G4]="1000 6000 32000"  [G5]="1000 6000 32000"
  [M]="300 1500 6000"  [M2]="300 1500 6000"  [S]="300 1500 6000"  [S2]="300 1500 6000"  [S3]="300 1500 6000"  [M3]="300 1500 6000"
  [N]="200 800 3200"   [N2]="200 800 3200"
  [O]="3000 15000 75000" )
# 每次外层迭代的"操作数"（= 判据里的 op 单位）
declare -A UNITS=( [A]=32 [B]=32 [C]=32 [D]=32 [E]=1 [F]=8 [G]=8 [G2]=8
                   [C2]=32 [E2]=1 [G4]=1 [G5]=1 [M]=16 [M2]=16 [S]=32 [S2]=32 [S3]=32 [M3]=18 [O]=1
                   [N]=32 [N2]=32 )

# ---- 真核 RTL 文件清单 -----------------------------------------------------
RTLFILES=$( { find rtl -name '*_pkg.sv' | sort
             find rtl -name '*.sv' ! -name '*_pkg.sv' | sort; } | tr '\n' ' ')
[ -f verification/tb/core/openpif_core_dut_rtl.sv ] || { echo "[mb] 缺 verification/tb/core/openpif_core_dut_rtl.sv" >&2; exit 2; }

echo "[mb] out=$OUT"
echo "[mb] cc=$CC"
echo "[mb] kernels=$KERNELS quick=$QUICK probe=$PROBE jobs=$JOBS threads=$THREADS"

# ---- 1) 编译 ---------------------------------------------------------------
scales_of() {
  local k=$1 list=${REPS[$1]}
  if [ "$QUICK" -eq 1 ]; then
    set -- $list; shift $(( $# > 2 ? $# - 2 : 0 )); echo "$@"
  else
    echo "$list"
  fi
}

MANIFEST="$OUT/manifest.tsv"
: > "$MANIFEST"
BUILD_FAIL=0
for k in $KERNELS; do
  src=${SRC[$k]:-}
  [ -n "$src" ] || { echo "[mb] 未知 kernel: $k" >&2; exit 2; }
  for rep in $(scales_of "$k"); do
    elf="$OUT/build/${k}_${rep}.elf"
    if [ "$NO_BUILD" -eq 0 ]; then
      if ! "$CC" -march=rv64imac -mabi=lp64 -mcmodel=medany -nostdlib -nostartfiles \
            -Wl,--build-id=none -I "$SRC_DIR" -DREP="$rep" -T "$LD_SCRIPT" \
            -o "$elf" "$SRC_DIR/$src" > "$OUT/build/${k}_${rep}.log" 2>&1; then
        echo "[mb] 编译失败: $k REP=$rep（见 $OUT/build/${k}_${rep}.log）" >&2
        BUILD_FAIL=1; continue
      fi
    fi
    [ -f "$elf" ] || { echo "[mb] 缺 ELF: $elf（--no-build 时需先构建）" >&2; BUILD_FAIL=1; continue; }
    printf '%s\t%s\t%s\t%s\n' "$k" "$rep" "${UNITS[$k]}" "$elf" >> "$MANIFEST"
  done
done
[ "$BUILD_FAIL" -eq 0 ] || { echo "[mb] 有编译失败，终止" >&2; exit 1; }

# ---- 2) 跑仿真 -------------------------------------------------------------
max_rep_of() { set -- ${REPS[$1]}; local m=0; for r in "$@"; do [ "$r" -gt "$m" ] && m=$r; done; echo "$m"; }

RUNFAIL=0
while IFS=$'\t' read -r k rep units elf; do
  rd="$OUT/run/${k}_${rep}"
  mkdir -p "$rd"
  args=(--elf "$elf" --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$RTLFILES"
        --max-cycles "$MAXC" --mem-latency 1 --no-trace --jobs "$JOBS" --threads "$THREADS"
        --log-dir "$rd")
  if [ "$PROBE" -eq 1 ] && [ "$rep" = "$(max_rep_of "$k")" ]; then
    args+=(--plusarg +wh --plusarg +wh2 --plusarg +fe3 --plusarg +lu)
  fi
  echo "[mb] run $k REP=$rep ..."
  if ! bash utils/run_core_rtl.sh "${args[@]}" > "$rd/harness.log" 2>&1; then
    echo "[mb] WARN: $k REP=$rep 运行未 pass（见 $rd/harness.log）"
    RUNFAIL=1
  fi
done < "$MANIFEST"

# ---- 3) 判定表 -------------------------------------------------------------
python3 - "$OUT" "$MANIFEST" <<'PY'
import json, os, re, sys, csv

out, manifest = sys.argv[1], sys.argv[2]
rows = []
for line in open(manifest):
    k, rep, units, elf = line.rstrip("\n").split("\t")
    rd = os.path.join(out, "run", f"{k}_{rep}")
    rec = dict(k=k, rep=int(rep), units=int(units),
               cycles=None, retired=None, status="missing", pmu=[None] * 10)
    rj = os.path.join(rd, "result.json")
    if os.path.exists(rj):
        j = json.load(open(rj))
        rec.update(cycles=j.get("cycles"), retired=j.get("retired"), status=j.get("status"))
        m = re.search(r"MB:([0-9a-fA-F,]+)", j.get("uart", "") or "")
        if m:
            vals = [int(x, 16) for x in m.group(1).rstrip(",").split(",")]
            if len(vals) == 10:
                rec["pmu"] = vals
    dump = os.path.join(rd, "mem.dump")
    if os.path.exists(dump):   # 兼容旧口径（+dump 落内存）
        snap = {}
        for ln in open(dump):
            a, _, d = ln.partition(" ")
            try: a = int(a, 16); d = int(d.strip(), 16)
            except ValueError: continue
            if 0x80001800 <= a <= 0x80001848 and (a - 0x80001800) % 8 == 0:
                snap[(a - 0x80001800) // 8] = d
        if snap:
            rec["pmu"] = [snap.get(i) for i in range(10)]
    rows.append(rec)

# ---- 判据表（design intent）-----------------------------------------------
# ref: 结构上限（按 rtl 的发射端口分配算出的可达值，作为"意图"标称）；
# ok: 仍算符合意图的上界；suspect: 越过即 SUSPECT（能力 bug 线）。
#   发射端口分配（rtl/issue/openpif_iq.sv:658 起）：ALU 3 + BR 1 + MD 1 + FP 1 + MEM 2 = 8。
#   ⇒ 纯整数流的结构上限是 **ALU 3 条/拍**（exec 有 4 个 ALU 口 ALU_PORTS=4，但 P3 与 BR
#     共用发射口）；因此"A 期望 IPC 4–6"在本设计上不可能成立，本表按实测结构上限判定。
SPEC = {
 "A":  dict(name="独立 ALU 吞吐",   unit="add",   ref=1/3,  ok=0.36, suspect=0.40,
            intent="ALU 发口 3 ⇒ IPC 3（33 ALU/迭代 → 11 拍）",
            ev="拍数斜率 + PMU 0x33/0x28"),
 "B":  dict(name="依赖 ALU 链",     unit="add",   ref=1.00, ok=1.05, suspect=1.20,
            intent="IPC 1.0（ALU 延迟 1 拍 + 写回前递）",
            ev="拍数斜率 + PMU 0x28"),
 "C":  dict(name="独立 load 吞吐",  unit="ld",    ref=0.50, ok=0.55, suspect=0.60,
            intent="MEM 发口 2 ⇒ 2 load/拍（同 line 稳态命中）",
            ev="拍数斜率 + PMU 0x0D/0x35"),
 "D":  dict(name="依赖 load 链",    unit="ld",    ref=3.00, ok=3.15, suspect=3.60,
            intent="L1D 命中 3 拍（FASTHIT=0）；load-to-use 4 拍",
            ev="拍数斜率 + PMU 0x0D/0x35"),
 "E":  dict(name="taken 分支密集",  unit="分支",  ref=5/3,  ok=2.40, suspect=7.00,
            intent="5 ALU + 1 taken/6 条 ⇒ ALU 口下限 1.67 拍；SUSPECT=IPC<1（每分支都 flush）",
            ev="拍数斜率 + PMU 0x37/0x06"),
 "F":  dict(name="not-taken 密集",  unit="单元",  ref=25/24, ok=1.35, suspect=1.60,
            intent="24 add+8 beq/8 单元 ⇒ ALU 口下限 1.04 拍/单元（IPC≈3.1）",
            ev="拍数斜率 + PMU 0x37/0x06"),
 "G":  dict(name="call/ret 链",     unit="pair",  ref=1.00, ok=4.00, suspect=10.00,
            intent="RAS 命中 ⇒ 2–4 拍/pair（无 recovery）",
            ev="拍数斜率（不用 [cat] ret_tgt = 统计假象）"),
 "G2": dict(name="call/jal 链(G对照)", unit="pair", ref=1.00, ok=4.00, suspect=10.00,
            intent="不经 RAS 的两条 taken 分支 ⇒ 与 G 同量级即 RAS 正常",
            ev="拍数斜率 + PMU 0x37"),
 "C2": dict(name="独立 load(同16B窗)", unit="ld", ref=0.50, ok=0.55, suspect=0.60,
            intent="C 的对照：不跨 16 B 窗口 ⇒ 判别『跨窗』还是『单数据口』",
            ev="拍数斜率 + PMU 0x0D"),
 "E2": dict(name="taken 分支(每14条)", unit="分支", ref=13/3, ok=5.00, suspect=7.00,
            intent="13 ALU/迭代 ⇒ 下限 4.33 拍；与 E 比可分离每条 taken 的固定气泡",
            ev="拍数斜率 + PMU 0x27/0x37"),
 "G4": dict(name="call/ret 稀疏", unit="pair", ref=13/3, ok=5.50, suspect=8.00,
            intent="1 pair 摊在 15 条指令里：13 ALU 下限 4.33 拍；与 E2 差 = ret 的边际代价",
            ev="拍数斜率 + PMU 0x08/0x09"),
 "G5": dict(name="call/ret 后向(call)", unit="pair", ref=13/3, ok=5.50, suspect=8.00,
            intent="G4 的方向对照：判断病理是否与 jal 方向/目标区域有关",
            ev="拍数斜率 + PMU 0x06/0x08"),
 "M":  dict(name="1 ld + 1 sd 混合", unit="mem",   ref=0.50, ok=0.55, suspect=1.00,
            intent="backend.md「2 拍内 2 load + 2 store」⇒ ld+st 应 2 条/拍",
            ev="拍数斜率 + PMU 0x0D/0x0F"),
 "M2": dict(name="ld + sd(异行)", unit="mem",   ref=0.50, ok=0.55, suspect=1.00,
            intent="M 的对照：store 换到 +128 B 的另一行，判别是否同 line 干扰",
            ev="拍数斜率 + PMU 0x0D/0x0F"),
 "S":  dict(name="纯 store 吞吐", unit="st",   ref=1.00, ok=1.05, suspect=1.20,
            intent="文档「1 store/cycle 写 L1D」",
            ev="拍数斜率 + PMU 0x0F"),
 "S2": dict(name="store 跨 32 行", unit="st",  ref=1.00, ok=1.05, suspect=1.20,
            intent="S 的对照：32 条 store 分散到 32 个不同 64 B 行",
            ev="拍数斜率 + PMU 0x0F"),
 "S3": dict(name="store 32 个不同地址", unit="st", ref=1.00, ok=1.05, suspect=1.20,
            intent="S/S2 的第三次对照：去掉同址 WAW 重复",
            ev="拍数斜率 + PMU 0x0F"),
 "M3": dict(name="ld:st=3.6:1 混合", unit="mem", ref=20/18, ok=1.18, suspect=1.40,
            intent="端口模型 max(14 load/1, 4 store/0.25)/18 = 1.11 拍/mem（实测吻合）",
            ev="拍数斜率 + PMU 0x0D/0x0F"),
 "N":  dict(name="mac 累加相关链", unit="mac", ref=1.00, ok=1.10, suspect=1.50,
            intent="G-ISA-XA-2：累加数由前一条产生时 1 周期（IQ 早唤醒 + M1/E2 晚旁路）",
            ev="拍数斜率（A/B：-DQY_MAC_ACC_WAKE_NO 应退到 ~4.0）"),
 "N2": dict(name="mac 无依赖吞吐", unit="mac", ref=1.00, ok=1.10, suspect=1.50,
            intent="N 的对照：P4 单 MDU 口 ⇒ 1 mac/拍；接近 N 即「相关性不再加拍」",
            ev="拍数斜率"),
 "O":  dict(name="空循环(标定)",     unit="iter",  ref=None, ok=None, suspect=None,
            intent="标定外层循环自身开销（不参与判定）",
            ev="拍数斜率"),
}

def slope(xs, ys):
    """最小二乘斜率；返回 (slope, intercept, max相对残差)"""
    n = len(xs)
    mx, my = sum(xs) / n, sum(ys) / n
    den = sum((x - mx) ** 2 for x in xs)
    s = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / den
    b = my - s * mx
    res = 0.0
    for x, y in zip(xs, ys):
        fit = s * x + b
        if fit > 0:
            res = max(res, abs(y - fit) / fit)
    return s, b, res

def fmt(v, nd=3):
    return "n/a" if v is None else f"{v:.{nd}f}"

import unicodedata
def dw(s):
    """显示宽度（CJK 宽字符占 2 列），保证表格在等宽终端里对齐"""
    return sum(2 if unicodedata.east_asian_width(c) in ("W", "F") else 1 for c in s)
def pad(s, w, right=False):
    s = str(s); fill = " " * max(0, w - dw(s))
    return fill + s if right else s + fill

HEAD = [("K", 3), ("内核", 20), ("单位", 6), ("规模点(REP)", 22), ("cyc/op", 8),
        ("instr/op", 9), ("IPC", 7), ("意图", 8), ("偏差", 8), ("证据来源", 34), ("判定", 8)]
NUM_COLS = {4, 5, 6, 7, 8}   # 右对齐的数值列

by_k = {}
for r in rows:
    by_k.setdefault(r["k"], []).append(r)

lines = []
def emit(s=""):
    lines.append(s); print(s)

emit()
emit("=" * 132)
emit("能力微基准判定表（真核 Verilator / mem_latency=1 / 三点斜率消常数开销）")
emit("=" * 132)

def emit_row(cells, widths):
    emit("  ".join(pad(c, w, right=(i in NUM_COLS)) for i, (c, w) in enumerate(zip(cells, widths))))

WIDTHS = [w for _, w in HEAD]
emit_row([h for h, _ in HEAD], WIDTHS)
emit("-" * 132)

verdicts = {}
details = []

def cyc_of(r):
    """窗口拍数：优先用 kernel 内 mcycle 快照（不含 UART 打印段），fallback 用 result.json"""
    return r["pmu"][0] if r["pmu"][0] else r["cycles"]
def ins_of(r):
    return r["pmu"][1] if r["pmu"][1] else r["retired"]

for k in [x for x in SPEC if x in by_k]:
    spec = SPEC[k]
    recs = [r for r in by_k[k] if r["cycles"] and r["status"] == "pass"]
    recs.sort(key=lambda r: r["rep"])
    if len(recs) < 2:
        emit_row([k, spec["name"], spec["unit"], "—", "RUN FAIL", "", "", "", "", spec["ev"], "FAIL"], WIDTHS)
        verdicts[k] = "FAIL"
        continue
    xs = [r["rep"] for r in recs]
    cyc, _, res_c = slope(xs, [cyc_of(r) for r in recs])
    ins, _, res_i = slope(xs, [ins_of(r) for r in recs])
    units = recs[0]["units"]
    cyc_op = cyc / units
    ins_op = ins / units
    ipc = ins / cyc
    scale_txt = "/".join(str(r["rep"]) for r in recs)

    if spec["ref"] is None:
        verdict = "标定"
        dev_txt = "—"
        intent_txt = "—"
    else:
        dev = (cyc_op / spec["ref"] - 1.0) * 100.0
        dev_txt = f"{dev:+.1f}%"
        intent_txt = fmt(spec["ref"], 2)
        if cyc_op > spec["suspect"]:
            verdict = "SUSPECT"
        elif cyc_op > spec["ok"]:
            verdict = "WARN"
        else:
            verdict = "OK"
    verdicts[k] = verdict
    emit_row([k, spec["name"], spec["unit"], scale_txt, f"{cyc_op:.3f}", f"{ins_op:.3f}",
              f"{ipc:.3f}", intent_txt, dev_txt, spec["ev"], verdict], WIDTHS)
    details.append((k, spec, recs, cyc_op, ins_op, ipc, res_c, res_i, cyc, ins))

emit("-" * 132)
emit("OK = 在 / 好于设计意图；WARN = 差于标称但在意图容差内；SUSPECT = 劣于意图 >20%（或越过界限）")

# ---- 逐项细节：原始点 + 线性度 + PMU 事件率 --------------------------------
emit()
emit("=" * 132)
emit("明细（原始规模点 / 线性度 = 稳态证据 / 同轮 PMU 事件率，取最大规模点，每 1000 op）")
emit("=" * 132)
EV = ["mcycle", "minstret", "misp_redir(0x37)", "fe_stall(0x27)", "be_stall(0x28)",
      "iq_empty(0x33)", "load_use(0x35)", "l1d_miss(0x0D)", "l1i_miss(0x02)", "cond_misp(0x06)"]
for k, spec, recs, cyc_op, ins_op, ipc, res_c, res_i, cyc, ins in details:
    emit(f"\n[{k}] {spec['name']} — 意图: {spec['intent']}")
    emit(f"    规模点: " + ", ".join(f"REP={r['rep']}: mcycle={cyc_of(r)} minstret={ins_of(r)}"
                                    f" ipc={ins_of(r)/cyc_of(r):.3f}"
                                    f" (harness cycles={r['cycles']})" for r in recs))
    emit(f"    斜率: {cyc:.1f} cyc/iter, {ins:.1f} instr/iter → cyc/op={cyc_op:.3f}"
         f" instr/op={ins_op:.3f} IPC={ipc:.3f}  线性度: cyc残差≤{res_c*100:.1f}%"
         f" instr残差≤{res_i*100:.1f}%")
    top = recs[-1]
    if any(v is not None for v in top["pmu"]):
        pmu = top["pmu"]
        ops = top["rep"] * spec.get("_units", 1) if False else top["rep"] * top["units"]
        per = lambda v: (v / ops * 1000.0) if v is not None else None
        parts = []
        for nm, v in zip(EV[2:], pmu[2:]):
            if v is None: continue
            parts.append(f"{nm}={per(v):.1f}" if nm not in ("fe_stall(0x27)", "be_stall(0x28)", "iq_empty(0x33)")
                         else f"{nm}={v/top['cycles']*1000:.0f}‰cyc")
        emit("    PMU: " + ", ".join(parts))
    if k == "G":
        emit("    注：ret 目标对错不看 [cat] ret_tgt（pred_target 单值比较 = 统计假象，"
             "spec/ip/pmu.md §4.4）；只用 cyc/pair。")

# ---- CSV ------------------------------------------------------------------
with open(os.path.join(out, "microbench.csv"), "w", newline="") as f:
    w = csv.writer(f)
    w.writerow(["kernel", "rep", "units", "cycles", "retired", "ipc", "status",
                "mcycle", "minstret", "misp_redir", "fe_stall", "be_stall", "iq_empty",
                "load_use", "l1d_miss", "l1i_miss", "cond_misp"])
    for r in rows:
        ipc = (r["retired"] / r["cycles"]) if (r["cycles"] and r["retired"]) else ""
        w.writerow([r["k"], r["rep"], r["units"], r["cycles"], r["retired"], ipc, r["status"]] + r["pmu"])

with open(os.path.join(out, "microbench.txt"), "w") as f:
    f.write("\n".join(lines) + "\n")

sus = [k for k, v in verdicts.items() if v == "SUSPECT"]
fail = [k for k, v in verdicts.items() if v == "FAIL"]
emit()
emit("判定汇总: " + ", ".join(f"{k}={verdicts[k]}" for k in verdicts))
if sus:
    emit("SUSPECT 项（需要根因）: " + " ".join(sus))
if fail:
    emit("运行失败项: " + " ".join(fail))
emit(f"产物: {out}/microbench.csv  {out}/microbench.txt")
sys.exit(1 if (sus or fail) else 0)
PY
rc=$?
echo "[mb] 判定表写入 $OUT/microbench.txt"
exit $rc
