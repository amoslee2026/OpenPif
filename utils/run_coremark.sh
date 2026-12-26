#!/usr/bin/env bash
# run_coremark.sh — CoreMark/MHz 出分器：模型分支（默认）+ RTL 分支（--dut rtl）。
#
# 模型分支：models/model_v2/cmd/coremark（openpif 计时模型）→ logs/perf/latest/coremark.json
#           （子代理 logs/perf/<scope>/coremark-<id>.json），`"dut":"model"`。
# RTL 分支：真核 Verilator（verification/tb/core/openpif_core_dut_rtl.sv，S-ELF）
#           → logs/perf/rtl/latest/coremark.json（子代理 logs/perf/rtl/<scope>/<id>/coremark.json），
#           `"dut":"rtl"`。只有仿真到 tohost 且 `status=pass`、`tohost==iters+1` 才落 JSON；
#           否则退出 1 且不写（陈旧 JSON 先移入 temp/deleted/）。
#
# 口径：score = iters*1e6/cycles（CoreMark/MHz，ITERS=10 为 EEMBC 官方口径）。
# 退出码：0 = 出分成功（RTL 分支不按 9.0 门判死，门禁由 SC-1-11 的 jq 读 JSON 判）；
#         1 = 仿真/校验失败或不达标（模型分支 score<7.0、RTL 分支未 pass）；
#         2 = 用法/输入错误。
#
# 用法:
#   bash utils/run_coremark.sh                       # 模型，默认 ELF/iters
#   bash utils/run_coremark.sh --iters 10 --elf PATH
#   bash utils/run_coremark.sh --dut rtl --iters 10  # 真核 Verilator（约 3.4M 拍）
#   bash utils/run_coremark.sh --dut rtl --iters 1 --no-trace
#   bash utils/run_coremark.sh --dut rtl --mem-latency 0 --ecc-bypass --fast-x   # 变量扫描
#   bash utils/run_coremark.sh --dut rtl --rtl-dir /path/to/other/rtl             # A/B 另一棵 RTL
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/utils/paths.sh"    # 路径统一配置（唯一出处）
cd "$ROOT"

CFG=openpif
ELF=${CORE_MARK_ELF:-$QY_COREMARK_ELF}
ITERS=${CORE_MARK_ITERS:-10}
DUT=model
MEM_LATENCY=1
ECC_BYPASS=0
FAST_X=0
SIM_ARGS=()      # 透传给 run_core_rtl.sh 的仿真 plusarg（如 +perfmon / +qyms）
FP_ONLY=0        # --fingerprint-only：只验 status/指纹，不校验 tohost==iters+1 与 CRC golden
JOBS=${CORE_MARK_JOBS:-$(nproc 2>/dev/null || echo 2)}
if [ "${JOBS:-0}" -gt 16 ]; then JOBS=16; fi
THREADS=8
MAX_CYCLES=""
TRACE=1
RTL_DIR=rtl
# 退休数下限护栏：CoreMark i10 正常约 3.0e6 条；装载/桩/tohost 出错会产生
# "到了 tohost 但只退休了几百条"的假 PASS，这里下限压死（i1 也有 ~3e5）。
MIN_RETIRED=10000
ALLOW_DIRTY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --cfg) CFG=$2; shift 2 ;;
    --elf) ELF=$2; shift 2 ;;
    --iters) ITERS=$2; shift 2 ;;
    --dut) DUT=$2; shift 2 ;;
    --mem-latency) MEM_LATENCY=$2; shift 2 ;;
    --ecc-bypass) ECC_BYPASS=1; shift ;;
    --fast-x) FAST_X=1; shift ;;
    --plusarg) SIM_ARGS+=("$2"); shift 2 ;;
    --plusarg=*) SIM_ARGS+=("${1#--plusarg=}"); shift ;;
    --jobs) JOBS=$2; shift 2 ;;
    --threads) THREADS=$2; shift 2 ;;
    --max-cycles) MAX_CYCLES=$2; shift 2 ;;
    --no-trace) TRACE=0; shift ;;
    --fingerprint-only) FP_ONLY=1; shift ;;
    --rtl-dir) RTL_DIR=$2; shift 2 ;;
    --allow-dirty) ALLOW_DIRTY=1; shift ;;
    -h|--help) awk 'NR>1 && /^set -euo/{exit} NR>1{sub(/^# ?/,""); print}' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
case "$DUT" in model|rtl) ;; *) echo "--dut must be model|rtl (got $DUT)" >&2; exit 2 ;; esac
case "$ITERS" in ''|*[!0-9]*) echo "--iters must be a positive integer" >&2; exit 2 ;; esac

if [ ! -f "$ELF" ]; then
  echo "coremark ELF not found: $ELF" >&2
  echo "build it with: ARCH=\"-march=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64d\" bash models/model_v2/cmd/coremark/build_coremark.sh $ITERS $(dirname "$ELF")" >&2
  exit 2
fi

# 输出目录：RTL 分支 logs/perf/rtl[/<scope>/<id>]；模型分支 logs/perf[/<scope>/<id>]
BASE=$(python3 utils/wbs_log.py dir perf --per-agent)
mkdir -p temp/deleted

# ---------------------------------------------------------------- RTL 分支 --
if [ "$DUT" = rtl ]; then
  case "$BASE" in
    */perf/latest) OUT=${BASE%/latest}/rtl/latest ;;
    */perf/*)      OUT=$(printf '%s' "$BASE" | sed 's#/perf/#/perf/rtl/#') ;;
    *)             OUT=$BASE/rtl ;;
  esac
  if [ -n "${CORE_MARK_OUT:-}" ]; then OUT=$CORE_MARK_OUT; fi
  # 判据 JSON 只由 scoring fixture 写（2026-12-04）：非 scoring ELF（如探索夹具/他人基线）
  # 若也写 latest，会把 SC-1-17 的 check_cmd 读数切走（实测被 xpack ELF 覆盖成 6.73）。
  SCORING_ELF=${COREMARK_SCORING_ELF:-${QY_COREMARK_ELF:-$ROOT/testbenchs/coremark-xpack-i10/coremark.elf}}
  if [ -z "${CORE_MARK_OUT:-}" ] && [ "$(readlink -f "$ELF")" != "$(readlink -f "$SCORING_ELF" 2>/dev/null)" ]; then
    SHA8=$(sha256sum "$ELF" | cut -c1-8)
    OUT=$ROOT/logs/perf/rtl/aux/$SHA8
    echo "[run_coremark] non-scoring ELF ⇒ 输出隔离到 $OUT（不覆盖 latest）"
  fi
  JSON=$OUT/coremark.json
  mkdir -p "$OUT"
  DUTSRC=${CORE_MARK_DUT_SRC:-$ROOT/verification/tb/core/openpif_core_dut_rtl.sv}
  [ -f "$DUTSRC" ] || { echo "RTL wrapper not found: $DUTSRC" >&2; exit 2; }
  [ -d "$RTL_DIR" ] || { echo "RTL dir not found: $RTL_DIR" >&2; exit 2; }
  # 脏树护栏（2026-11-24 事故）：rtl/ 下有未跟踪/未提交的 .sv（例如别人正在写的
  # rtl/debug/*.sv）时，文件清单会把它们一起编进去 —— 轻则编译失败，重则静默改变
  # rtl_fingerprint 让性能证据与冻结快照对不上。默认拒跑，显式 --allow-dirty 才放行。
  case "$(readlink -f "$RTL_DIR")" in
    "$(readlink -f "$ROOT/rtl")")
      if [ "$ALLOW_DIRTY" -ne 1 ] && git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
        dirty=$(git -C "$ROOT" status --porcelain -- rtl 2>/dev/null || true)
        if [ -n "$dirty" ]; then
          echo "[run_coremark] REFUSE: rtl/ 不干净，性能证据会与冻结快照脱钩：" >&2
          printf '%s\n' "$dirty" | sed 's/^/  /' >&2
          echo "  -> 先在干净提交上跑（改动搬到 worktree），或显式 --allow-dirty" >&2
          exit 3
        fi
      fi
      ;;
  esac
  # 包文件优先，其余按路径排序（run_core_rtl 会按给定顺序传给 Verilator）
  RTL_FILES=$( { find "$RTL_DIR" -name '*_pkg.sv' | sort
                 find "$RTL_DIR" -name '*.sv' ! -name '*_pkg.sv' | sort; } )
  [ -n "$RTL_FILES" ] || { echo "no .sv under $RTL_DIR" >&2; exit 2; }
  [ -n "$MAX_CYCLES" ] || MAX_CYCLES=$((ITERS * 6000000))
  RUNLOG=$OUT/run/sim.log
  # 陈旧 JSON 立即失效：运行失败时不能留下上一轮的绿证
  mv -f "$JSON" temp/deleted/ 2>/dev/null || true
  RTL_ARGS=(--elf "$ELF" --max-cycles "$MAX_CYCLES" --mem-latency "$MEM_LATENCY"
            --dut-src "$DUTSRC" --rtl-extra "$RTL_FILES" --jobs "$JOBS"
            --tohost-expect "$((ITERS + 1))" --log-dir "$OUT/run" --threads "$THREADS"
            --min-retired "$MIN_RETIRED")
  if [ "$TRACE" -ne 1 ]; then RTL_ARGS+=(--no-trace); fi
  if [ "$ECC_BYPASS" -eq 1 ]; then RTL_ARGS+=(--ecc-bypass); fi
  if [ "$FAST_X" -eq 1 ]; then RTL_ARGS+=(--fast-x); fi
  if [ ${#SIM_ARGS[@]} -gt 0 ]; then
    for a in "${SIM_ARGS[@]}"; do RTL_ARGS+=(--plusarg "$a"); done
  fi
  echo "[run_coremark] dut=rtl iters=$ITERS mem_latency=$MEM_LATENCY ecc_bypass=$ECC_BYPASS fast_x=$FAST_X jobs=$JOBS threads=$THREADS"
  echo "[run_coremark] elf=$ELF sha256=$(sha256sum "$ELF" | cut -d' ' -f1)"
  echo "[run_coremark] rtl=$RTL_DIR files=$(printf '%s\n' "$RTL_FILES" | wc -l) out=$OUT"
  t0=$(date +%s.%N)
  # 2026-12-01 用户口径：输出隔离（CORE_MARK_OUT）时 i10 可并行——仿真 cycles 是
  # 确定性量，192 核足以承载多个并行仿真；CoreMark 计分只看 cycles，不看 wall clock。
  # 串行只为保护共享可变路径 logs/perf/rtl/latest（后跑者会覆盖判据 JSON）。
  # 构建冲突已由 obj-<指纹> + per-BUILD flock 解决。
  if [ -n "${CORE_MARK_OUT:-}" ] && [ -z "${QY_PERF_LOCK+x}" ]; then
    export QY_PERF_LOCK=0
  fi
  # i10 is a perf measurement; global simulation lock is now opt-in only (QY_PERF_LOCK=1);
  # default non-blocking so simulations never block RTL iteration.
  if ! QY_SIM_CLASS=perf bash utils/run_core_rtl.sh "${RTL_ARGS[@]}"; then
    echo "[run_coremark] REFUSE: RTL 仿真未 pass（tohost 未到或不匹配），不写 $JSON；详见 $RUNLOG" >&2
    exit 1
  fi
  t1=$(date +%s.%N)
  WALL=$(python3 -c 'import sys; print("%.1f"%(float(sys.argv[2])-float(sys.argv[1])))' "$t0" "$t1")

  CM_FP_ONLY=$FP_ONLY \
  python3 - "$OUT" "$ITERS" "$ELF" "$MEM_LATENCY" "$ECC_BYPASS" "$FAST_X" "$JOBS" "$THREADS" "$MAX_CYCLES" "$WALL" "$RTL_DIR" <<'PY'
import hashlib, json, os, sys
fp_only = os.environ.get("CM_FP_ONLY") == "1"   # --fingerprint-only：只验 status/指纹
out, iters, elf, meml, ecc, fastx, jobs, threads, maxc, wall, rtldir = sys.argv[1:12]
iters = int(iters); meml = int(meml); ecc = int(ecc); fastx = int(fastx)
jobs = int(jobs); threads = int(threads); maxc = int(maxc); wall = float(wall)
res = json.load(open(os.path.join(out, "run", "result.json")))
sha = hashlib.sha256(open(elf, "rb").read()).hexdigest()

problems = []
if res.get("status") != "pass":
    problems.append("status=%r" % res.get("status"))
# ⚠️ 变异/AB 跑的口径陷阱（I-393）：本脚本的判据是 `tohost == iters+1`。
# 若用 `--iters N`（N≠10）配合工作目录里 iters=10 的 ELF，会得到
# "tohost=11 != iters+1" 的 REFUSE —— 那是**期望值错配**，不是 RTL 算错。
# 变异反证一律：① 用 `--iters 10`；或 ② 直接看 `run/result.json` 的
# `status` / `crc`（crc 期望 0xfcaf）/ `retired`，不看本脚本的 REFUSE 行。
# @spec-why --fingerprint-only：只要 fp 时不需要迭代数匹配（ELF 由 --iters 决定，10 迭代 ELF 跑 --iters 1
# 必然 tohost=11），否则会得到 "tohost=11 != iters+1" 的假 REFUSE、连 coremark.json 都不落
# （2026-11-28 实测：想说"fp 是否 86be4875"，结果整个证据链没写成）。该开关只跳过迭代数/CRC 期望，
# 仍要求 status==pass 与 elf_sha256 一致。
if not fp_only:
    if res.get("tohost") != iters + 1:
        problems.append("tohost=%r != iters+1=%d" % (res.get("tohost"), iters + 1))
    if res.get("tohost_expected") not in (None, iters + 1):
        problems.append("tohost_expected=%r != %d" % (res.get("tohost_expected"), iters + 1))
if res.get("elf_sha256") and res["elf_sha256"] != sha:
    problems.append("elf_sha256 mismatch: sim=%s file=%s" % (res["elf_sha256"], sha))
cycles = int(res.get("cycles") or 0)
retired = int(res.get("retired") or 0)
if cycles <= 0 or retired <= 0:
    problems.append("cycles/retired not positive")
if problems:
    print("[run_coremark] REFUSE: " + "; ".join(problems), file=sys.stderr)
    sys.exit(1)

# CRC：result.json 从 UART 的 `crcfinal : 0x...` 解析（CoreMark 自身的校验值，
# 不是某个内存地址的 store 落点）；EEMBC 已知 golden: 1 iter=0xe714, 10 iter=0xfcaf。
GOLDEN = {1: 0xe714, 10: 0xfcaf}
crc = res.get("crc")
crc_val = int(crc, 16) if isinstance(crc, str) else None
if crc_val is None:
    crc_ok, note = None, "no crcfinal line in UART output"
elif iters in GOLDEN:
    crc_ok = (crc_val == GOLDEN[iters])
    note = "UART crcfinal vs EEMBC golden for iters=%d (0x%x)" % (iters, GOLDEN[iters])
else:
    crc_ok, note = None, "crcfinal=0x%x parsed from UART; no golden registered for iters=%d" % (crc_val, iters)

# RTL 源指纹：路径+内容 sha256，用于 A/B 归因（含未提交改动）
h = hashlib.sha256()
files = []
for root, _dirs, names in os.walk(rtldir):
    for n in names:
        if n.endswith((".sv", ".svh", ".vh")):   # `include 切片：段文件也是 RTL 源
            files.append(os.path.join(root, n))
# @spec-why 键必须与调用形态无关：早期直接把 os.walk(rtldir) 产出的字符串喂进去 ⇒ 用 --rtl-dir 传绝对路径
# 时同一棵树会得到不同 fp（2026-11-28 实测：同内容 'rtl/…' = b565523a 与 '/abs/…/rtl/…' = 6fb0fa3f），
# rev-<fp> 证据目录也随之分叉。归一化成 'rtl/<relpath>'：默认 rtldir=rtl 时值不变（历史证据仍可复算）。
_RTL_BASE = os.path.dirname(os.path.abspath(rtldir))
# @spec-why 清单用 os.walk（含未跟踪的新 .sv）：漏掉新增模块会让 A/B 假 bit-exact；宁可让生成物扰动 fp。
# fp 只在**静止树**上有效：取数前 `git status --porcelain rtl/` 应为空且不在 merge/switch 中，
# 否则会得到既不属于任何 commit 的第三值（2026-11-28 实测 86be4875 vs 61c7f208）。
for p in sorted(files):
    rel = os.path.relpath(os.path.abspath(p), _RTL_BASE).replace(os.sep, "/")
    h.update(rel.encode()); h.update(b"\0")
    h.update(hashlib.sha256(open(p, "rb").read()).digest())
rtl_fp = h.hexdigest()

# isa/cflags/gcc 只作元数据（不参与任何判据）：优先读构建目录的 cflags.txt
# （同一次构建的产物，见 models/model_v2/cmd/coremark/build_coremark.sh）；拿不到才按同 sha256
# 从模型 JSON 继承，仍拿不到就保持 null 并在 cflags_note 里写明来源缺失。
cflags_file = os.path.join(os.path.dirname(os.path.abspath(elf)), "cflags.txt")
arch = opt = gcc_ver = None
if os.path.isfile(cflags_file):
    with open(cflags_file) as fh:
        for line in fh:
            k, _, v = line.rstrip("\n").partition("=")
            if k == "arch":
                arch = v
            elif k == "opt":
                opt = v
            elif k == "gcc_version":
                gcc_ver = v
isa = None
if arch:
    for tok in arch.split():
        if tok.startswith("-march="):
            isa = tok[len("-march="):]
            break
cflags = ("%s %s" % (arch, opt)).strip() if arch and opt else None
if cflags:
    cflags_note = "from %s" % cflags_file
else:
    cflags_note = "missing %s; " % cflags_file
    try:
        m = json.load(open("logs/perf/latest/coremark.json"))
        if m.get("elf_sha256") == sha:
            isa = isa or m.get("isa")
            cflags = m.get("cflags")
    except Exception:
        pass
    cflags_note += ("inherited from matching model JSON" if cflags
                    else "no matching model JSON; cflags unknown")

score = iters * 1e6 / cycles
data = {
    "dut": "rtl",
    "cfg": "openpif",
    "elf": os.path.abspath(elf),
    "elf_sha256": sha,
    "isa": isa,
    "cflags": cflags,
    "gcc": gcc_ver,
    "cflags_note": cflags_note,
    "iters": iters,
    # @spec-why --fingerprint-only 的产物**不是**性能证据：迭代数与 ELF 不匹配（tohost 期望被跳过），
    # 后来人若当 i10 数引用会得到错误基线。用这两个字段把它钉死在"只用于指纹"的用途上。
    "profile": ("fingerprint-only" if fp_only else "full"),
    "authoritative_cycles": (not fp_only),
    "cycles": cycles,
    "retired": retired,
    "ipc": round(retired / cycles, 4),
    "score": round(score, 4),
    "cm_per_mhz": round(score, 4),
    "crc": crc,
    "crc_ok": crc_ok,
    "crc_note": note,
    "tohost": res.get("tohost"),
    "tohost_expected": iters + 1,
    "mem_latency": meml,
    "ecc_bypass": bool(ecc),
    "fast_x": bool(fastx),
    "jobs": jobs,
    "threads": threads,
    "max_cycles": maxc,
    "trace_enabled": os.path.exists(os.path.join(out, "run", "trace.log")),
    "wall_time_s": wall,
    "rtl_dir": os.path.abspath(rtldir),
    "rtl_fingerprint": rtl_fp,
    # 指纹的"根"与文件数：fp 口径是**调用者工作树**下的 rtl/，从别处用绝对路径调用会静默哈希另一棵树
    # （2026-11-28 实测：根 checkout 61c7f208 vs main-doc afe18bf2）。把 root/files 写进证据，
    # 让"这 fp 是哪棵树的"可事后机检，而不是靠人回忆。
    "rtl_root": os.path.abspath(rtldir),
    "rtl_files": len(files),
    # 编译期 -D 不进 rtl_fingerprint（只哈希文件内容）⇒ 同 fp 可能对应不同配置
    # （2026-12-07 实测：16d4ce45a 同 fp 同时得到 asm9 1,359,617 与 1,416,072，差在
    #  QY_RTL_DEFINES=OPENPIF_CFG_TIMING）。把 defines 与其哈希一起写入证据。
    "rtl_defines": os.environ.get("QY_RTL_DEFINES", ""),
    "cfg_fingerprint": hashlib.sha256(
        (rtl_fp + "|" + os.environ.get("QY_RTL_DEFINES", "")).encode("utf-8", "surrogateescape")
    ).hexdigest(),
    "run_log": os.path.join(out, "run", "sim.log"),
    "result_json": os.path.join(out, "run", "result.json"),
    "date": res.get("date"),
}
dst = os.path.join(out, "coremark.json")
tmp = dst + ".tmp-%d" % os.getpid()
json.dump(data, open(tmp, "w"), indent=2)
os.replace(tmp, dst)
# 不可变副本（按 rtl_fingerprint）：`latest/` 会在下次运行被重建，不能当长期证据。
# 与 run_rtl.sh 的指纹口径一致；goal.tsv 的 evidence 指向 rev-<fp>/coremark.json。
if rtl_fp:
    revdir = os.path.join(os.path.dirname(os.path.abspath(out)),
                          "rev-" + rtl_fp[:16] + ("-fponly" if fp_only else ""))
    os.makedirs(revdir, exist_ok=True)
    rev = os.path.join(revdir, "coremark.json")
    tmp2 = rev + ".tmp-%d" % os.getpid()
    json.dump(data, open(tmp2, "w"), indent=2)
    os.replace(tmp2, rev)
    print("[run_coremark] evidence copy %s" % rev)
print("[run_coremark] dut=rtl score=%.4f ipc=%.4f cycles=%d retired=%d iters=%d crc_ok=%s wall=%ss"
      % (data["score"], data["ipc"], cycles, retired, iters, crc_ok, wall))
print("[run_coremark] dut=rtl wrote %s" % dst)
PY
  echo "[run_coremark] DONE dut=rtl wall=${WALL}s"
  echo "[run_coremark] NOTE: SC-1-11 门 score>=9.0 由 jq 读 $JSON 判定（本脚本不按门退出）"
  exit 0
fi

# -------------------------------------------------------------- 模型分支 --
if [ -n "${CORE_MARK_OUT:-}" ]; then
  OUT=$CORE_MARK_OUT
  JSON=$OUT/coremark.json
else
  OUT=$BASE
  JSON=$(python3 utils/wbs_log.py file perf coremark --ext .json)
fi
mkdir -p "$(dirname "$JSON")"
tmp=$(mktemp)
cleanup() { mv -f "$tmp" temp/deleted/ 2>/dev/null || true; }
trap cleanup EXIT
echo "[run_coremark] dut=model cfg=$CFG iters=$ITERS elf=$ELF"
(cd models/model_v2 && go run ./cmd/coremark --elf "$ELF" --iters "$ITERS" --cfg "$CFG") >"$tmp"
python3 - "$tmp" "$JSON" "$ELF" <<'PY'
import json, os, sys
raw = json.load(open(sys.argv[1]))
score = raw["cm_per_mhz"] if raw["cm_per_mhz"] is not None else 0.0
out = {
    "dut": "model",
    "cfg": raw["cfg"],
    "elf": raw["elf"],
    "elf_sha256": raw["elf_sha256"],
    "isa": raw["isa"],
    "cflags": raw["cflags"],
    "iters": raw["iters"],
    "cycles": raw["cycles"],
    "retired": raw["retired"],
    "ipc": raw["ipc"],
    "score": round(score, 4),
    "cm_per_mhz": round(score, 4),
    "crc_ok": raw["crc_ok"],
    "golden_checked": raw["golden_checked"],
    "mispredicts": raw["mispredicts"],
    "l1d_miss": raw["l1d_miss"],
    "l2_miss": raw["l2_miss"],
    "l1i_miss": raw["l1i_miss"],
    "load_use_stalls": raw["load_use_stalls"],
    "iq_empty_cycles": raw["iq_empty_cycles"],
    "fetch_stall_cycles": raw["fetch_stall_cycles"],
    "date": raw.get("date"),
}
# cflags.txt（同一次构建的产物）优先于 cmd 里的默认/历史记录；缺失时保留 cmd 的值。
cflags_file = os.path.join(os.path.dirname(os.path.abspath(sys.argv[3])), "cflags.txt")
arch = opt = gcc_ver = None
if os.path.isfile(cflags_file):
    with open(cflags_file) as fh:
        for line in fh:
            k, _, v = line.rstrip("\n").partition("=")
            if k == "arch":
                arch = v
            elif k == "opt":
                opt = v
            elif k == "gcc_version":
                gcc_ver = v
if arch and opt:
    out["cflags"] = ("%s %s" % (arch, opt)).strip()
    for tok in arch.split():
        if tok.startswith("-march="):
            out["isa"] = tok[len("-march="):]
            break
    out["cflags_note"] = "from %s" % cflags_file
else:
    out["cflags_note"] = "missing arch/opt in %s; cflags from build record" % cflags_file
out["gcc"] = gcc_ver
json.dump(out, open(sys.argv[2], "w"), indent=2)
print("[run_coremark] dut=model score=%s ipc=%.4f cycles=%d crc_ok=%s -> %s"
      % (out["score"], out["ipc"], out["cycles"], out["crc_ok"], sys.argv[2]))
sys.exit(0 if out["score"] >= 7.0 else 1)
PY
mv -f "$tmp" temp/deleted/ 2>/dev/null || true
