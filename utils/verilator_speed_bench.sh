#!/usr/bin/env bash
# verilator_speed_bench.sh — Verilator 构建参数的受控微基准（官方 TB 通道）
#
# 做什么
#   同一份 RTL 上，按「一次只改一个变量」构建多个 vendor_sim 变体，对每个变体跑
#   N 轮代表用例，记录 wall / cycles / cycles/s；并**与参考变体 (--ref) 交替执行**，
#   用「同轮比值」抵消宿主抖动（本机 100+ 线程邻居能把同一二进制拖慢 ≥2×，见
#   reports/verification/verilator_speed.md §5）。
#
# 产物
#   <out>/runs.tsv            逐次原始数据（含 core health = ALU 探针秒数、loadavg）
#   <out>/summary.md          中位数表 + 同轮比值表
#   <out>/<variant>/build.log 构建日志；<variant>/.build_wall 构建墙钟
#   <out>/raw/<variant>/*.log 每次仿真的完整输出（Verilator 自报 walltime/speed）
#
# 用法
#   bash utils/verilator_speed_bench.sh --reps 3 --cases hello_world,coremark,ISA_FP
#   bash utils/verilator_speed_bench.sh --ref v0_base --variant "t4=--threads 4" \
#        --variant "o3=-CFLAGS -O3" --max-cycles 100000
#   bash utils/verilator_speed_bench.sh --list          # 只打印默认变体表
#   bash utils/verilator_speed_bench.sh --reuse         # 已有二进制则不重建
#
# 口径（与 docs/verilator-performance-guide.md §7 一致）
#   * 绑核：taskset -c $PIN；PIN 默认 180。**绑核前先看 ALU 探针**：本机 SMT 兄弟被
#     邻居占用时同一核慢 1.6×，脚本把探针结果写进 runs.tsv 的 alu_s 列。
#   * 低优先级：nice -n 5；记录 /proc/loadavg（同机 peer 是 ±2× 方差的主因）。
#   * wall 取 Verilator 自报 `walltime`（eval 起点到 $finish），另记 /usr/bin/time WALL。
#   * cycles 取 `RESULT <case> <status> <cycles>`；同一 ELF 上是确定量，不随负载变。
#     `+max_cycles` 截断时 status=FAIL 是**窗口截断**，不是功能失败。
#   * 参考交替：--ref 非空时，每轮先跑参考再跑各变体；summary 给出 var/ref 逐轮比值中位数，
#     跨小时的宿主漂移因此不进 AB 结论。
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

TS=$(date -u +%Y%m%dT%H%M%SZ)
OUT="logs/perf/verilator_speed/$TS"
BUILD_ROOT=/tmp/vspeed/b
JOBS=32
REPS=3
PIN=180
CASES=hello_world,coremark,ISA_FP
MAX_CYCLES=0x3000000
CASE_ROOT=""     # 用例镜像目录（<case>/<case>.hex|.json）；默认本树 logs/vendor_tb/build
REUSE=0
LIST_ONLY=0
REF=""           # 参考变体名（必须也在变体表里）；非空时逐轮交替
declare -a VNAME=() VARGS=()

# 默认变体表：name 前缀编号保持「按浓度」排序便于阅读；args 为空 = 与 run_vendor_tb.sh 同口径。
DEFAULT_VARIANTS=(
  "v0_base|"
  "v1_threads2|--threads 2"
  "v2_threads4|--threads 4"
  "v3_threads8|--threads 8"
  "v4_xunique|--x-assign unique --x-initial unique --x-initial-edge"
  "v5_cxxO3|-CFLAGS -O3"
  "v6_cxxO2|-CFLAGS -O2"
  "v7_vO3|-O3"
  "v8_noassert|--no-assert"
  "v9_split|--output-split 20000 --output-split-cfuncs 20000"
  "v10_prof|--prof-cfuncs"
)

usage() { sed -n '2,/^set -uo/p' "$0" | sed 's/^# \{0,1\}//' | sed '$d'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --cases)      CASES=$2; shift 2 ;;
    --reps)       REPS=$2; shift 2 ;;
    --pin)        PIN=$2; shift 2 ;;
    --jobs)       JOBS=$2; shift 2 ;;
    --out)        OUT=$2; shift 2 ;;
    --build-root) BUILD_ROOT=$2; shift 2 ;;
    --max-cycles) MAX_CYCLES=$2; shift 2 ;;
    --case-root)  CASE_ROOT=$2; shift 2 ;;
    --ref)        REF=$2; shift 2 ;;
    --variant)    VNAME+=("${2%%=*}"); VARGS+=("${2#*=}"); shift 2 ;;
    --reuse)      REUSE=1; shift ;;
    --list)       LIST_ONLY=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ ${#VNAME[@]} -eq 0 ]; then
  for v in "${DEFAULT_VARIANTS[@]}"; do
    VNAME+=("${v%%|*}"); VARGS+=("${v#*|}")
  done
fi
if [ "$LIST_ONLY" -eq 1 ]; then
  for i in "${!VNAME[@]}"; do printf '%-14s %s\n' "${VNAME[$i]}" "${VARGS[$i]}"; done
  exit 0
fi

mkdir -p "$OUT" "$BUILD_ROOT" temp/deleted
OUT_ABS=$(cd "$OUT" && pwd)

# ---- 源文件表：与 run_vendor_tb.sh 完全一致（package 前置，其余按名排序）----------
PKGS=$(find rtl -name '*_pkg.sv' | sort | tr '\n' ' ')
NON=$(find rtl -name '*.sv' ! -name '*_pkg.sv' | sort | tr '\n' ' ')
SRCS="verification/tb/vendor/tb_vendor_core.sv verification/tb/vendor/vendor_axi_ram.sv $PKGS $NON"
SRC_FP=$(for f in $SRCS; do stat -c '%n %s %Y' "$f"; done | md5sum | cut -d' ' -f1)
echo "[vsb] src_fp=$SRC_FP srcs=$(echo $SRCS | wc -w) out=$OUT" | tee "$OUT/meta.txt"
printf 'start_utc=%s\nloadavg_start=%s\nnproc=%s\nverilator=%s\npin=%s\nreps=%s\njobs=%s\nmax_cycles=%s\nref=%s\n' \
  "$TS" "$(</proc/loadavg)" "$(nproc)" "$(verilator --version)" "$PIN" "$REPS" "$JOBS" "$MAX_CYCLES" "${REF:-none}" \
  >> "$OUT/meta.txt"
git -C "$ROOT" rev-parse HEAD >> "$OUT/meta.txt" 2>/dev/null || true

# ---- 核况探针：与邻居无关的纯 ALU 依赖链（0.4 s 量级）------------------------------
ALU="$OUT/.alu"; ALU_SRC="$OUT/.alu.c"
printf 'int main(){volatile unsigned long x=1; for(unsigned long i=0;i<300000000UL;i++) x=x*1664525u+1013904223u; return (int)(x&1);}\n' > "$ALU_SRC"
gcc -O1 -o "$ALU" "$ALU_SRC" 2>/dev/null || echo "[vsb] WARN: ALU 探针编译失败（core health 记 NA）" >&2
alu_probe() { [ -x "$ALU" ] && taskset -c "$PIN" /usr/bin/time -f '%e' "$ALU" 2>&1 | tail -1 || echo NA; }

# ---- 用例元数据（boot/base 来自 run_vendor_tb.sh 写的 <case>.json）-----------------
declare -A C_HEX C_BOOT C_BASE
[ -n "$CASE_ROOT" ] || CASE_ROOT="$ROOT/logs/vendor_tb/build"
IFS=',' read -r -a CLIST <<< "$CASES"
for c in "${CLIST[@]}"; do
  d="$CASE_ROOT/$c"
  [ -f "$d/$c.hex" ] || { echo "[vsb] FATAL: 缺 $d/$c.hex（先跑 bash utils/run_vendor_tb.sh --local --cases $c 生成用例镜像，或用 --case-root 指向已有镜像目录）" >&2; exit 2; }
  C_HEX[$c]="$(cd "$d" && pwd)/$c.hex"
  if [ -f "$d/$c.json" ]; then
    read -r b h < <(python3 -c 'import json,sys;m=json.load(open(sys.argv[1]));print(hex(m["entry"]),hex(m["base"]))' "$d/$c.json")
  else b=0x80000000; h=0x80000000; fi
  C_BOOT[$c]=$b; C_BASE[$c]=$h
done

declare -A BUILT=() NTH=()
# 每个变体的线程数：--threads N 的构建必须给 N 个逻辑核，否则 N 条 mtask 抢 1 个核，
# 测出来的是「线程互踩」而不是 mtask 收益（本单踩过：t2 绑单核测出慢 20×）。
for i in "${!VNAME[@]}"; do
  n=1
  if [[ "${VARGS[$i]}" =~ --threads[[:space:]]+([0-9]+) ]]; then n=${BASH_REMATCH[1]}; fi
  NTH["${VNAME[$i]}"]=$n
done

# ---- 构建 -------------------------------------------------------------------------
build_one() {
  local name=$1 extra=$2 dir bin b0 b1
  dir="$BUILD_ROOT/$name"
  mkdir -p "$dir"
  bin="$dir/vendor_sim"
  if [ "$REUSE" -eq 1 ] && [ -x "$bin" ]; then
    echo "[vsb] $name: 复用 $bin"
    [ -f "$dir/.build_wall" ] || echo 0 > "$dir/.build_wall"
    return 0
  fi
  b0=$(date +%s)
  # shellcheck disable=SC2086
  if ! nice -n 5 verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
        $extra --top-module tb_vendor_core -j "$JOBS" \
        -Mdir "$dir" -o vendor_sim $SRCS > "$dir/build.log" 2>&1; then
    echo "[vsb] $name: BUILD FAIL（$dir/build.log）" >&2
    tail -20 "$dir/build.log" >&2
    return 1
  fi
  b1=$(date +%s)
  echo "$((b1 - b0))" > "$dir/.build_wall"
  echo "[vsb] $name: 构建 $((b1 - b0))s（$dir）"
}

run_one() {   # $1=name $2=case $3=rep $4=tag(ref|var)
  local name=$1 c=$2 rep=$3 tag=$4 log n cpu
  log="$OUT/raw/$name/$c.r$rep.log"
  mkdir -p "$(dirname "$log")"
  n=${NTH[$name]:-1}
  if [ "$n" -le 1 ]; then cpu="$PIN"; else cpu="$PIN-$((PIN + n - 1))"; fi
  # shellcheck disable=SC2086
  /usr/bin/time -f 'OUTER_WALL %e USER %U SYS %S RSS %M' \
    nice -n 5 taskset -c "$cpu" "$BUILD_ROOT/$name/vendor_sim" \
      "+case=$c" "+hex=${C_HEX[$c]}" "+report=$OUT/raw/$name/$c.r$rep.report" \
      "+print=$OUT/raw/$name/$c.r$rep.print.log" "+max_cycles=$MAX_CYCLES" +latency=1 \
      "+boot_pc=${C_BOOT[$c]}" "+hex_base=${C_BASE[$c]}" +no_shadow_prf \
      > "$log" 2>&1
  echo "tag=$tag rc=$?" >> "$log"
}

record() {    # $1=name $2=case $3=rep $4=tag
  local name=$1 c=$2 rep=$3 tag=$4 log st cyc vw ow cs cps la alu
  log="$OUT/raw/$name/$c.r$rep.log"
  st=$(grep -oE 'RESULT [^ ]+ ([A-Za-z_/]+)' "$log" | tail -1 | awk '{print $3}')
  cyc=$(grep -oE 'RESULT [^ ]+ [A-Za-z_/]+ [0-9]+' "$log" | tail -1 | awk '{print $4}')
  vw=$(grep -oE 'walltime [0-9.]+ s' "$log" | tail -1 | awk '{print $2}')
  ow=$(grep -oE 'OUTER_WALL [0-9.]+' "$log" | tail -1 | awk '{print $2}')
  cs=$(grep -oE 'cpu [0-9.]+ s' "$log" | tail -1 | awk '{print $2}')
  cps=$(python3 -c 'import sys;c,w=sys.argv[1:3];print("%.0f"%(float(c)/float(w)) if float(w or 0)>0 else 0)' "${cyc:-0}" "${vw:-0}" 2>/dev/null || echo 0)
  alu=$("$ALU" >/dev/null 2>&1; taskset -c "$PIN" /usr/bin/time -f '%e' "$ALU" 2>&1 | tail -1)
  la=$(cut -d' ' -f1-3 /proc/loadavg | tr ' ' '/')
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$name" "$c" "$rep" "$tag" "${st:-NONE}" "${cyc:-0}" "${vw:-?}" "${ow:-?}" "${cs:-?}" "$cps" "$alu" "$la" \
    >> "$OUT/runs.tsv"
  echo "[vsb] $name $c r$rep($tag): status=${st:-NONE} cycles=${cyc:-0} wall=${vw:-?}s cps=$cps alu=${alu}s load=$la"
}

: > "$OUT/runs.tsv"
printf 'variant\tcase\trep\ttag\tstatus\tcycles\tvlt_wall_s\touter_wall_s\tcpu_s\tcps\talu_s\tloadavg\n' >> "$OUT/runs.tsv"

# ---- 阶段 1：全部构建（构建不与测量交错，避免互相抬升墙钟）------------------------
for i in "${!VNAME[@]}"; do
  build_one "${VNAME[$i]}" "${VARGS[$i]}" && BUILT["${VNAME[$i]}"]=1
done

# ---- 阶段 2：测量（--ref 时逐轮交替；同轮比值可抵消宿主漂移）----------------------
for c in "${CLIST[@]}"; do
  for rep in $(seq 1 "$REPS"); do
    for i in "${!VNAME[@]}"; do
      name=${VNAME[$i]}
      [ -n "${BUILT[$name]+x}" ] || continue
      [ "$name" = "$REF" ] && continue
      if [ -n "$REF" ] && [ -n "${BUILT[$REF]+x}" ]; then
        run_one "$REF" "$c" "$rep" ref;  record "$REF" "$c" "$rep" ref
      fi
      run_one "$name" "$c" "$rep" var; record "$name" "$c" "$rep" var
    done
  done
done

printf 'end_utc=%s\nloadavg_end=%s\n' "$(date -u +%Y%m%dT%H%M%SZ)" "$(</proc/loadavg)" >> "$OUT/meta.txt"

# ---- 汇总（中位数 + 同轮比值）------------------------------------------------------
python3 - "$OUT" <<'PY'
import csv, sys, statistics as st, collections, os
out = sys.argv[1]
rows = list(csv.DictReader(open(os.path.join(out, "runs.tsv")), delimiter="\t"))
by = collections.OrderedDict()
for r in rows:
    by.setdefault((r["variant"], r["case"]), []).append(r)
lines = ["| variant | case | status | cycles | wall med (s) | cps med | cps min-max | alu med | n |",
         "|---|---|---|---|---|---|---|---|---|"]
base = {}
for (v, c), rs in by.items():
    w = [float(r["vlt_wall_s"]) for r in rs if r["vlt_wall_s"] not in ("?", "")]
    cp = [float(r["cps"]) for r in rs if r["cps"]]
    alu = [r["alu_s"] for r in rs if r["alu_s"] not in ("NA", "")]
    if not w:
        continue
    med = st.median(w)
    cyc = rs[0]["cycles"]
    base.setdefault(c, st.median(cp) if cp else 0)
    lines.append("| %s | %s | %s | %s | %.3f | %s | %s-%s | %s | %d |" % (
        v, c, rs[0]["status"], cyc, med,
        ("%.0f" % st.median(cp)) if cp else "?", ("%.0f" % min(cp)) if cp else "?",
        ("%.0f" % max(cp)) if cp else "?", (alu[0] if alu else "-"), len(rs)))
lines += ["", "| variant | case | cps vs base (median ratio) |", "|---|---|---|"]
for (v, c), rs in by.items():
    cp = [float(r["cps"]) for r in rs if r["cps"]]
    if not cp:
        continue
    b = base.get(c) or 0
    lines.append("| %s | %s | %s |" % (v, c, ("x%.2f" % (st.median(cp) / b)) if b else "?"))

# 同轮比值（--ref 模式）：每个 rep 的 var/ref
refcps = {}
ratios = collections.defaultdict(list)
for r in rows:
    if not r["cps"]:
        continue
    if r["tag"] == "ref":
        refcps[r["case"]] = float(r["cps"])
    elif r["tag"] == "var":
        ref = refcps.get(r["case"])
        if ref:
            ratios[(r["variant"], r["case"])].append(float(r["cps"]) / ref)
if ratios:
    lines += ["", "| variant | case | same-round var/ref median | per-round samples |", "|---|---|---|---|"]
    for (v, c), rs in ratios.items():
        lines.append("| %s | %s | x%.2f | %s |" % (
            v, c, st.median(rs), " ".join("x%.2f" % x for x in rs)))
open(os.path.join(out, "summary.md"), "w").write("\n".join(lines) + "\n")
print("\n".join(lines))
PY

echo "[vsb] 完成：$OUT/runs.tsv, $OUT/summary.md"
