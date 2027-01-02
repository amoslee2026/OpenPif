#!/usr/bin/env bash
# phase_stress.sh — I-198 相位压力一键跑：定向用例相位矩阵 + 交付态官方用例 N 次重复性
#
# 两件事（可分开跑）：
#   A) --matrix（默认）：verification/testcases/directed/ibuf_race 的相位矩阵
#        mem_latency(1..4) × IDLE_N(0..7) × ECALL_K(1..4 的子集)
#        每格 **同 binary 跑 2 次**（只有仿真相位在变）
#        判据：status=pass ∧ tohost=1 ∧ mcause!=2
#   B) --official-n N：交付态 `--cases sleep` 与 `--cases coremark` 各跑 N 次
#        （走 utils/run_vendor_tb.sh，每次**重建镜像** ⇒ 覆盖镜像/相位差异）
#        统计 PASS 率与 cycle min/median/max
#
# 产物：logs/phase_stress/<TS>/matrix.md（表）+ matrix.tsv + 每格 result.json/sim.log
#
# 用法:
#   bash utils/phase_stress.sh                          # A，默认矩阵
#   bash utils/phase_stress.sh --matrix --reps 3
#   bash utils/phase_stress.sh --lat 1,2 --idle 0,7 --k 1,4
#   bash utils/phase_stress.sh --official-n 10          # B（本机 Verilator）
#   bash utils/phase_stress.sh --official-n 10 --official-remote   # B（远端节点 VCS）
#   bash utils/phase_stress.sh --all                    # A + B
#
# 环境：QY_RTL_DEFINES 可给 RTL 定义（默认空 = 交付态 IBUF_BYPASS=1/L1D_FASTHIT=0）
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

TS=$(date +%Y%m%dT%H%M%SZ)
OUT=${OUT:-logs/phase_stress/$TS}
ITERS=${ITERS:-64}
MAX_CYCLES=${MAX_CYCLES:-2000000}
REPS=${REPS:-2}
BUILD=${BUILD:-tb/core/build}

LATS="1 2 3 4"
IDLES="0 1 2 3 4 5 6 7"
KS="1  2 3 4"
FENCE_IS="0"
SMCS="0"
TIMERS="0"
GRID=0
NO_ASSERT=0
CHANNEL=${CHANNEL:-tb-core}     # tb-core | official
MODE_MATRIX=0
OFFICIAL_N=0
OFFICIAL_CASES="sleep coremark"
LOCAL=1
JOBS=${JOBS:-8}
REBUILD=0
DUMP_ELFS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --matrix)          MODE_MATRIX=1 ;;
    --lat)             shift; LATS=${1//,/ } ;;
    --idle)            shift; IDLES=${1//,/ } ;;
    --k)               shift; KS=${1//,/ } ;;
    --fencei)          shift; FENCE_IS=${1//,/ } ;;
    --smc)             shift; SMCS=${1//,/ } ;;
    --timer)           shift; TIMERS=${1//,/ } ;;
    --grid)            GRID=1 ;;
    --tb-no-assert)    NO_ASSERT=1 ;;
    --channel)         shift; CHANNEL=$1 ;;
    --reps)            shift; REPS=$1 ;;
    --iters)           shift; ITERS=$1 ;;
    --max-cycles)      shift; MAX_CYCLES=$1 ;;
    --build-dir)       shift; BUILD=$1 ;;
    --log-dir)         shift; OUT=$1 ;;
    --jobs)            shift; JOBS=$1 ;;
    --rebuild)         REBUILD=1 ;;
    --structural-dump) DUMP_ELFS=1 ;;
    --official-n)      shift; MODE_MATRIX=0; OFFICIAL_N=$1 ;;
    --official-cases)  shift; OFFICIAL_CASES=${1//,/ } ;;
    --official-remote) LOCAL=0 ;;
    --all)             MODE_MATRIX=1; OFFICIAL_N=${OFFICIAL_N:-10} ;;
    -h|--help)         sed -n '2,28p' "$SELF" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
  shift
done
[ "$MODE_MATRIX" -eq 0 ] && [ "$OFFICIAL_N" -eq 0 ] && MODE_MATRIX=1
mkdir -p "$OUT"

log() { printf '[phase_stress] %s\n' "$*" >&2; }
RTLFILES=$( { find rtl -name '*_pkg.sv' | sort; find rtl -name '*.sv' ! -name '*_pkg.sv' | sort; } | tr '\n' ' ' )
DUT=verification/tb/core/openpif_core_dut_rtl.sv

# ============================ A) 定向相位矩阵 ============================
# 组合表：一行一个 "idle k lat fence_i smc timer"
build_combos() {
  local n k l f s t
  if [ "$GRID" -eq 1 ]; then
    for t in $TIMERS; do for f in $FENCE_IS; do for s in $SMCS; do
      for l in $LATS; do for k in $KS; do for n in $IDLES; do
        printf '%s %s %s %s %s %s\n' "$n" "$k" "$l" "$f" "$s" "$t"
      done; done; done
    done; done; done
    return
  fi
  # 主矩阵：k=1，lat 全档 × idle 全档
  for t in $TIMERS; do for f in $FENCE_IS; do for s in $SMCS; do
    for l in $LATS; do
      for n in $IDLES; do printf '%s %s %s %s %s %s\n' "$n" 1 "$l" "$f" "$s" "$t"; done
    done
  done; done; done
  # 次级：ecall 间隔 2..4，取 idle 子集 × lat 子集（timer 模式只用 t=0 那一档）
  local nsub="" lsub=""
  for n in $IDLES; do case "$n" in 0|3|7) nsub="$nsub $n";; esac; done
  for l in $LATS; do case "$l" in 1|3) lsub="$lsub $l";; esac; done
  for t in $TIMERS; do for f in $FENCE_IS; do for s in $SMCS; do
    for k in $KS; do
      [ "$k" = 1 ] && continue
      [ "$t" != 0 ] && continue
      for l in $lsub; do
        for n in $nsub; do printf '%s %s %s %s %s %s\n' "$n" "$k" "$l" "$f" "$s" "$t"; done
      done
    done
  done; done; done
}

variant_sfx() { # f s t -> "f"/"s"/"t301"/"fst301"/""
  local x=""
  [ "$1" = 1 ] && x="${x}f"
  [ "$2" = 1 ] && x="${x}s"
  [ "$3" != 0 ] && x="${x}t${3}"
  printf '%s' "$x"
}

# 编译后缀：与 build.sh 的同名规则逐字一致 —— f, s, o(官方 TB), t<P>
elf_sfx() { # f s t
  local x=""
  [ "$1" = 1 ] && x="${x}f"
  [ "$2" = 1 ] && x="${x}s"
  [ "$CHANNEL" = official ] && x="${x}o"
  [ "$3" != 0 ] && x="${x}t${3}"
  printf '%s' "$x"
}

# 官方 TB 二进制：`run_vendor_tb.sh` 有两套构建目录（默认 vsim；XINIT=1 走 vsim_x）。
# 取**更新**的那份，否则改了 RTL 却静默跑旧 binary（2026-11-25 实测：18 格全红 mcause=- tohost=-）。
if [ -z "${OFFICIAL_SIM:-}" ]; then
  _a=logs/vendor_tb/build/vsim/vendor_sim
  _b=logs/vendor_tb/build/vsim_x/vendor_sim
  if [ -x "$_b" ] && { [ ! -x "$_a" ] || [ "$_b" -nt "$_a" ]; }; then OFFICIAL_SIM=$_b; else OFFICIAL_SIM=$_a; fi
fi

run_one() { # idle k lat f s t rep -> writes $d/result.json（tb-core）或 $d/sim.log（official）
  local n=$1 k=$2 l=$3 f=$4 s=$5 t=$6 r=$7
  local sfx; sfx=$(elf_sfx "$f" "$s" "$t")
  local d="$OUT/n${n}_k${k}_l${l}$(variant_sfx "$f" "$s" "$t")_r${r}"
  mkdir -p "$d"
  if [ "$CHANNEL" = official ]; then
    local elf="verification/testcases/directed/ibuf_race/build/ibuf_race_n${n}_k${k}${sfx}.elf"
    local hex="$d/digest.hex"
    python3 verification/tb/vendor/elf2hex.py "$elf" "$hex" --base 0x80000000 \
        --json "$d/digest.json" > "$d.elf2hex.log" 2>&1 || { echo 1 > "$d.rc"; return; }
    "$OFFICIAL_SIM" +case=ibuf_race +hex="$hex" +report="$d/report" \
        +print="$d/print.log" +max_cycles="$MAX_CYCLES" +latency="$l" \
        +boot_pc=0x80000000 +hex_base=0x80000000 +no_shadow_prf \
        > "$d/sim.log" 2>&1
    echo $? > "$d.rc"
    return
  fi
  local extra=()
  [ "$REBUILD" -eq 1 ] && extra+=(--rebuild)
  [ "$NO_ASSERT" -eq 1 ] && extra+=(--no-assert)
  bash utils/run_core_rtl.sh \
      --elf "verification/testcases/directed/ibuf_race/build/ibuf_race_n${n}_k${k}${sfx}.elf" \
      --max-cycles "$MAX_CYCLES" --mem-latency "$l" \
      --dut-src "$DUT" --rtl-extra "$RTLFILES" \
      --log-dir "$d" --tohost-expect 1 --min-retired 500 \
      --no-trace --jobs "$JOBS" --build-dir "$BUILD" "${extra[@]}" \
      > "$d.run.log" 2>&1
  echo $? > "$d.rc"
}

matrix() {
  local elfdir="verification/testcases/directed/ibuf_race/build"
  if [ "$CHANNEL" = official ]; then
    [ -x "$OFFICIAL_SIM" ] || { log "官方 TB 未构建：$OFFICIAL_SIM（先跑一次 bash utils/run_vendor_tb.sh --local --cases hello_world）"; return 3; }
    log "通道=official（verification/tb/vendor，+latency 旋钮；判据=退休流 __exit/__fail magic）"
  else
    log "通道=tb-core（verification/tb/core，+mem_latency 旋钮；判据=tohost）"
  fi
  log "编译相位变体（ITERS=$ITERS）"
  local n k l f s t
  local pairs=""
  while read -r n k l f s t; do pairs="$pairs $n:$k:$f:$s:$t"; done < <(build_combos)
  local uniq
  uniq=$(printf '%s\n' $pairs | sort -u | tr '\n' ' ')
  for p in $uniq; do
    n=${p%%:*}; local rest=${p#*:}; k=${rest%%:*}; rest=${rest#*:}
    f=${rest%%:*}; rest=${rest#*:}; s=${rest%%:*}; t=${rest##*:}
    local sfx; sfx=$(elf_sfx "$f" "$s" "$t")
    [ -f "$elfdir/ibuf_race_n${n}_k${k}${sfx}.elf" ] && continue
    local flags=()
    [ "$f" = 1 ] && flags+=(--fencei)
    [ "$s" = 1 ] && flags+=(--smc)
    [ "$CHANNEL" = official ] && flags+=(--tb-official)
    [ "$t" != 0 ] && flags+=("--timer=$t")
    ITERS=$ITERS bash verification/testcases/directed/ibuf_race/build.sh --idle "$n" --k "$k" "${flags[@]}" \
        >/dev/null 2>&1 || log "BUILD FAIL n${n}_k${k}${sfx}"
  done

  local tsv="$OUT/matrix.tsv"
  printf 'idle\tecall_k\tmem_lat\tfence_i\tsmc\ttimer\trep\tstatus\tcycles\ttohost\tmcause\trc\tlogdir\n' > "$tsv"
  local total=0 pass=0
  while read -r n k l f s t; do
    local i
    for i in $(seq 1 "$REPS"); do
      local sfx_v; sfx_v=$(variant_sfx "$f" "$s" "$t")
      local d="$OUT/n${n}_k${k}_l${l}${sfx_v}_r${i}"
      mkdir -p "$d"
      run_one "$n" "$k" "$l" "$f" "$s" "$t" "$i"
      local rc; rc=$(cat "$d.rc" 2>/dev/null || echo 9)
      local st=missing cyc=0 th=- mc=- verdict=FAIL
      if [ "$CHANNEL" = official ]; then
        read -r st cyc < <(grep -oE "RESULT ibuf_race (PASS|FAIL) [0-9]+" "$d/sim.log" 2>/dev/null | tail -1 | awk '{print tolower($3), $4}')
        [ -z "${st:-}" ] && st=missing
        th="-"; mc="-"
        # 官方 TB 判据：RESULT PASS；再独立校一次"没有 REASON crt0 __fail"
        if [ "$st" = pass ] && ! grep -qE "REASON crt0 __fail" "$d/sim.log" 2>/dev/null; then verdict=PASS; fi
      else
        if [ -f "$d/result.json" ]; then
          read -r st cyc th mc < <(python3 - "$d/result.json" <<'PY'
import json,sys
try:
    r=json.load(open(sys.argv[1]))
except Exception:
    print("bad 0 0 0"); raise SystemExit
print(r.get("status","bad"), r.get("cycles",0), r.get("tohost_hex","0"), r.get("mcause","0"))
PY
)
        fi
        # 判据：status=pass ∧ tohost==1 ∧ mcause!=2（独立于 harness 的 status 再校一遍）
        if [ "$st" = "pass" ] && [ "$th" = "0x1" ] && [ "$mc" != "2" ]; then verdict=PASS; fi
      fi
      [ "$verdict" = PASS ] && pass=$((pass+1))
      total=$((total+1))
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$n" "$k" "$l" "$f" "$s" "$t" "$i" "$verdict" "$cyc" "$th" "$mc" "$rc" "$d" >> "$tsv"
      printf '  %-32s %s cycles=%-8s tohost=%-18s mcause=%s\n' \
        "n${n}_k${k}_l${l}${sfx_v}_r${i}" "$verdict" "$cyc" "$th" "$mc" >&2
    done
  done < <(build_combos)

  # ---- 汇总表 ----
  python3 - "$tsv" "$OUT/matrix.md" "$REPS" <<'PY'
import sys, collections
tsv, out, reps = sys.argv[1], sys.argv[2], int(sys.argv[3])
rows=[l.rstrip("\n").split("\t") for l in open(tsv)][1:]
key=lambda r:(int(r[0]),int(r[1]),int(r[2]),int(r[3]),int(r[4]),int(r[5]))
cells=collections.OrderedDict()
for r in rows: cells.setdefault(key(r),[]).append(r)
tot=len(rows); npass=sum(1 for r in rows if r[7]=="PASS")
lines=[]
lines.append("# I-198 定向相位矩阵（phase_stress）\n")
lines.append("判据：status=PASS（tb-core: tohost=1 ∧ mcause≠2；official: RESULT PASS ∧ 无 crt0 __fail）；每格同 binary 跑 %d 次。\n"%reps)
lines.append("合计：**%d/%d PASS**（%.1f%%）\n"%(npass,tot,100.0*npass/max(tot,1)))
lines.append("| IDLE_N | ecall K | 延迟 | fence.i | SMC | timer P | 重复 | 结论 | cycles(min–max) | tohost | 失败签名 |")
lines.append("|---|---|---|---|---|---|---|---|---|---|---|")
for k,rs in cells.items():
    cyc=[int(r[8]) for r in rs if r[8].isdigit() and int(r[8])>0]
    bad=[r for r in rs if r[7]!="PASS"]
    verd = "PASS" if not bad else "**FAIL**"
    sig=""
    for r in bad:
        sig += "mcause=%s tohost=%s; "%(r[10],r[9])
    lines.append("| %d | %d | %d | %d | %d | %s | %d/%d | %s | %s | %s | %s |"%(
        k[0],k[1],k[2],k[3],k[4],("–" if k[5]==0 else k[5]),len(rs)-len(bad),len(rs),verd,
        (str(min(cyc))+"–"+str(max(cyc))) if cyc else "-",
        ",".join(r[9] for r in rs), sig.strip()))
open(out,"w").write("\n".join(lines)+"\n")
print("\n".join(lines))
PY
  log "矩阵：$pass/$total PASS -> $tsv / $OUT/matrix.md"
}

# ============================ B) 官方用例 N 次重复性 ============================
official() {
  local n=$OFFICIAL_N c i
  local tsv="$OUT/official.tsv"
  printf 'case\tidx\tstatus\tcycles\treport\tsummary\n' > "$tsv"
  for c in $OFFICIAL_CASES; do
    for i in $(seq 1 "$n"); do
      local d="$OUT/official-$c-r$i"
      local args=(--cases "$c")
      [ "$LOCAL" -eq 1 ] && args+=(--local)
      local t0; t0=$(date +%s)
      OUT="$d" bash utils/run_vendor_tb.sh "${args[@]}" > "$d.run.log" 2>&1
      local dt=$(( $(date +%s) - t0 ))
      local simlog="$d/$c.sim.log"
      local st=BLOCKED cyc=0
      if [ -f "$simlog" ]; then
        read -r st cyc < <(grep -oE "RESULT $c (PASS|FAIL|BLOCKED) [0-9]+" "$simlog" | tail -1 | awk '{print $3, $4}')
      fi
      [ -z "${st:-}" ] && st=BLOCKED
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$c" "$i" "$st" "${cyc:-0}" "$d" "$(date -d @$(( $(date +%s) - dt )) +%H:%M:%S 2>/dev/null)" >> "$tsv"
      printf '  %-9s r%-2s %-8s cycles=%-9s (%ss)\n' "$c" "$i" "$st" "${cyc:-?}" "$dt" >&2
    done
  done
  python3 - "$tsv" "$OUT/official.md" "$n" <<'PY'
import sys, statistics, collections
tsv,out,n=sys.argv[1],sys.argv[2],int(sys.argv[3])
rows=[l.rstrip("\n").split("\t") for l in open(tsv)][1:]
by=collections.OrderedDict()
for r in rows: by.setdefault(r[0],[]).append(r)
L=["# 交付态官方用例重复性（sleep / coremark，各 N=%d）\n"%n,
   "| case | PASS/总 | 最小 cycles | 中位 | 最大 | 离散度(max/min) | 失败签名 |",
   "|---|---|---|---|---|---|---|"]
for c,rs in by.items():
    ok=[r for r in rs if r[2]=="PASS"]
    cyc=sorted(int(r[3]) for r in rs if r[3].isdigit() and int(r[3])>0)
    bad=[r for r in rs if r[2]!="PASS"]
    med=int(statistics.median(cyc)) if cyc else 0
    spread=(max(cyc)/min(cyc)) if cyc else 0
    L.append("| %s | %d/%d | %s | %s | %s | %.4f | %s |"%(
        c,len(ok),len(rs),min(cyc) if cyc else "-",med if cyc else "-",
        max(cyc) if cyc else "-",spread,
        "; ".join("%s:%s"%(r[1],r[2]) for r in bad) or "-"))
L.append("")
L.append("逐次明细：`official.tsv`")
open(out,"w").write("\n".join(L)+"\n")
print("\n".join(L))
PY
}

[ "$MODE_MATRIX" -eq 1 ] && matrix
[ "$OFFICIAL_N" -gt 0 ] && official
log "完成：$OUT"
