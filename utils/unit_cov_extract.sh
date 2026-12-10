#!/usr/bin/env bash
# unit_cov_extract.sh — 从 verification/tb/unit/<block>/run.sh 提取单个 TB 的 VCS 覆盖率编译/运行参数。
#
# 为什么这样做：unit TB 的源文件表、top、`-G`/`-D` 宏、运行时 plusarg 都写在
# 各 block 的 run.sh 里（Verilator 口径）。覆盖率要的是同一份语料在 VCS 下编译
# 一遍，所以在本地用一个 `verilator` 桩执行 run.sh：桩被调用时记录 argv 并生成
# 一个占位可执行文件；run.sh 随后运行占位文件时，桩再记录运行参数。这样
# `run.sh` 仍是唯一真源，不维护第二份源文件表。
#
# 用法
#   utils/unit_cov_extract.sh --root ROOT --out OUT --block bpu --tb tb_openpif_hist
#
# 产物（相对 --out）
#   unit/<block>/<tb>.top     top module 名
#   unit/<block>/<tb>.src     每行一个 VCS 编译参数（源文件/`-I`/`-D`/`-G`，
#                             路径相对 ROOT；运行时由 job.sh 加 $D/ 前缀）
#   unit/<block>/<tb>.run     每行一个运行时 plusarg（路径已重写为相对 $D 或
#                             unit/files/...）
#   unit/<block>/<tb>.log     提取日志（run.sh 输出 + 被丢弃的 Verilator 选项）
#
# 退出码
#   0 = 已写出 .src/.top/.run
#   1 = 没有捕获到编译调用
#   2 = 参数/环境错误
set -uo pipefail

ROOT=""; OUT=""; BLOCK=""; TB=""
while [ $# -gt 0 ]; do
    case "$1" in
        --root) ROOT=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --block) BLOCK=$2; shift 2 ;;
        --tb) TB=$2; shift 2 ;;
        -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "unit_cov_extract: 未知参数 $1" >&2; exit 2 ;;
    esac
done
[ -n "$ROOT" ] && [ -n "$OUT" ] && [ -n "$BLOCK" ] && [ -n "$TB" ] \
    || { echo "unit_cov_extract: 需要 --root/--out/--block/--tb" >&2; exit 2; }
ROOT=$(cd "$ROOT" && pwd) || exit 2
OUT=$(mkdir -p "$OUT" && cd "$OUT" && pwd) || exit 2
RUNSH="$ROOT/verification/tb/unit/$BLOCK/run.sh"
[ -f "$RUNSH" ] || { echo "unit_cov_extract: 缺 $RUNSH" >&2; exit 2; }

STAGE="$OUT/unit/_extract/$BLOCK/$TB"
STUB="$OUT/unit/_stub"
LOG="$OUT/unit/$BLOCK/$TB.log"
CAP_ARGV="$STAGE/argv"
CAP_RUN="$STAGE/run"
mkdir -p "$STAGE" "$STUB" "$OUT/unit/$BLOCK"
: > "$CAP_ARGV"; : > "$CAP_RUN"

# ---- verilator 桩 -----------------------------------------------------------
# 记录 argv（每行一个参数，`--` 分隔两次调用），并生成 run.sh 期望的可执行文件。
cat > "$STUB/verilator" <<'EOS'
#!/bin/bash
# unit_cov_extract 桩：不编译，只记录 argv 并放置占位可执行文件。
cap="${UNIT_COV_CAP:?}"
run="${UNIT_COV_RUN:?}"
argv=("$@")
printf '%s\n' '--' >> "$cap"
printf '%s\n' "${argv[@]}" >> "$cap"
dir=""; out=""; top=""
i=0
while [ "$i" -lt "${#argv[@]}" ]; do
    case "${argv[$i]}" in
        -Mdir) dir=${argv[$((i+1))]:-}; i=$((i+2)) ;;
        -o) out=${argv[$((i+1))]:-}; i=$((i+2)) ;;
        --top-module) top=${argv[$((i+1))]:-}; i=$((i+2)) ;;
        *) i=$((i+1)) ;;
    esac
done
[ -n "$dir" ] || dir=$(pwd)
mkdir -p "$dir"
bin="$dir/${out:-V$top}"
cat > "$bin" <<EOF2
#!/bin/bash
printf '%s\n' "\$*" >> "$run"
echo "PASS $top"
exit 0
EOF2
chmod +x "$bin"
exit 0
EOS
chmod +x "$STUB/verilator"

export UNIT_COV_CAP="$CAP_ARGV" UNIT_COV_RUN="$CAP_RUN"
export PATH="$STUB:$PATH"
export BUILD_DIR="$STAGE/build" OUT_DIR="$STAGE/build"
export WBS_LOG_ID=""
( bash "$RUNSH" "$TB" ) > "$LOG" 2>&1
run_rc=$?
# 少数 run.sh（如 pic）没有“跑指定 TB”的入参，会以 unknown arg 退出；
# 这种情况下不传 TB 再跑一次，仍由同一个桩捕获编译/运行 argv。
if ! grep -q '^--$' "$CAP_ARGV" 2>/dev/null; then
    ( bash "$RUNSH" ) >> "$LOG" 2>&1
    run_rc=$?
fi
echo "run.sh($TB) rc=$run_rc" >> "$LOG"

# ---- 选一次编译调用（优先 --top-module == TB）-------------------------------
python3 - "$CAP_ARGV" "$ROOT" "$OUT" "$BLOCK" "$TB" "$LOG" <<'PY'
import os, shutil, sys
from pathlib import Path

cap, root, out, block, tb, log = sys.argv[1:7]
root = Path(root); out = Path(out)
inv = []
cur = None
for line in Path(cap).read_text(errors="replace").splitlines():
    if line == "--":
        if cur is not None:
            inv.append(cur)
        cur = []
        continue
    if cur is not None:
        cur.append(line)
if cur is not None:
    inv.append(cur)
if not inv:
    print("no verilator invocation captured", file=sys.stderr)
    sys.exit(1)

def top_of(a):
    for i, x in enumerate(a):
        if x == "--top-module" and i + 1 < len(a):
            return a[i + 1]
    return ""

want = tb
cand = [a for a in inv if top_of(a) == want] or inv
argv = cand[-1]
top = top_of(argv) or tb

# Verilator 专用选项（丢弃）与带值选项（丢弃值）
DROP = {"--binary", "--timing", "--public-flat-rw", "--language", "-j", "-o",
        "-Mdir", "--top-module", "-Wno-fatal", "--trace", "--trace-fst",
        "--assert", "--x-assign", "--x-initial", "--no-timing", "-CFLAGS"}
keep = []
dropped = []
i = 0
while i < len(argv):
    a = argv[i]
    if a in DROP:
        if a in ("-j", "-o", "-Mdir", "--top-module", "--language", "-CFLAGS"):
            i += 2
        else:
            i += 1
        dropped.append(a)
        continue
    if a.startswith(("-Wno-", "--", "-CFLAGS")):
        dropped.append(a); i += 1; continue
    if a.startswith("-I"):
        p = a[2:]
        if p.startswith(str(root)):
            a = "-I" + (os.path.relpath(p, root) if p != str(root) else ".")
        keep.append(a); i += 1; continue
    if a.startswith(("-D", "-G", "+define+", "+incdir+", "-P")):
        keep.append(a); i += 1; continue
    if a == "-f" and i + 1 < len(argv):
        keep.append("-f"); keep.append(argv[i + 1]); i += 2; continue
    if os.path.isfile(a):
        ap = Path(a)
        if ap.is_absolute() and str(ap).startswith(str(root) + "/"):
            keep.append(os.path.relpath(ap, root))
        else:
            keep.append(str(ap))
        i += 1; continue
    dropped.append(a); i += 1

# 同一文件在 run.sh 的源表里可能出现两次（如 l2 的 $PKGS 已含 bus_pkg，后面又
# 追加 $BUS_PKG_SRC）：Verilator 容忍重复，VCS 会报 "already declared"，这里去重。
seen = set()
uniq = []
for x in keep:
    if x in seen:
        continue
    seen.add(x)
    uniq.append(x)
keep = uniq
# VCS 要求包在使用前定义：把 params/types 提到最前（run.sh 里个别 TB 的
# 源表顺序是 Verilator 口径，包可能排在使用者之后）。
for pkg in ("rtl/common/openpif_params_pkg.sv",
            "rtl/common/openpif_types_pkg.sv"):
    if pkg in keep:
        keep.remove(pkg)
        keep.insert(0, pkg)

# 运行参数（占位可执行文件被 run.sh 调用的 argv），只取最后一次调用
runs = [l for l in Path(cap.replace("argv", "run")).read_text(errors="replace").splitlines() if l.strip()]
run_toks = runs[-1].split() if runs else []
files_dir = out / "unit" / "files" / block
rewritten = []
for tok in run_toks:
    # 形如 +vectors=/abs/path 或纯 /abs/path
    prefix, val = "", tok
    if tok.startswith("+") and "=" in tok:
        prefix, val = tok[:tok.index("=") + 1], tok[tok.index("=") + 1:]
    if val.startswith(str(root) + "/") or val.startswith(str(out) + "/"):
        p = Path(val)
        if p.is_file() and str(p).startswith(str(out) + "/"):
            files_dir.mkdir(parents=True, exist_ok=True)
            dst = files_dir / p.name
            if p.resolve() != dst.resolve():
                shutil.copyfile(p, dst)
            rewritten.append(prefix + os.path.relpath(dst, out).replace(os.sep, "/"))
        elif p.is_file():
            rewritten.append(prefix + os.path.relpath(p, root))
        else:
            rewritten.append(tok)
    else:
        rewritten.append(tok)

d = out / "unit" / block
(d / (tb + ".top")).write_text(top + "\n")
(d / (tb + ".src")).write_text("".join(x + "\n" for x in keep))
(d / (tb + ".run")).write_text("".join(x + "\n" for x in rewritten))
with open(log, "a") as fh:
    fh.write("\n[extract] top=%s sources=%d dropped=%s\n" % (top, len(keep), dropped))
    fh.write("[extract] run=%s\n" % rewritten)
print("extracted %s/%s top=%s src=%d run=%s" % (block, tb, top, len(keep), rewritten))
PY
