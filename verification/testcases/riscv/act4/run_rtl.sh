#!/usr/bin/env bash
# run_rtl.sh — SC-1-04 的 RTL 侧执行器：把 ACT4 自检 ELF 跑在 OPENPIF RTL 上。
#
# 背景
#   `verification/testcases/riscv/act4/run.sh` 原本只跑功能模型（utils/act_run.sh）。
#   ACT4 ELF 的 `tohost` 落在 cacheable DRAM（默认 0x8001_c000 / 0x8002_4000），
#   而 OPENPIF 的 sysmap 段 0 只把 0x8000_1000 这 4 KB 页设成 IO/NC；store 落
#   L1D 写回缓存，TB 的 AXI 监视口看不到，仿真会停在自检 ELF 的 `self_loop`。
#   本脚本因此对每个 ELF 做**只改两处指令**的重定位：把 `la t0,tohost` 的
#   auipc/addi 对改成 0x8000_1000（sysmap 段 0 的 IO 页），其余字节不动。
#   自检 ELF 内部签名校验不受影响（它按自己的地址读写）。
#
# 用法
#   bash verification/testcases/riscv/act4/run_rtl.sh                 # 全量 246 例
#   bash verification/testcases/riscv/act4/run_rtl.sh --group rv64i/I --group rv64i/M
#   bash verification/testcases/riscv/act4/run_rtl.sh --filter 'I-add-00*'
#   bash verification/testcases/riscv/act4/run_rtl.sh --max-cases 8 --jobs 8
#
# 产物: logs/act/rtl/latest/summary.json
#   { total, pass, fail, unsupported, full_corpus, cases:[{name,suite,status,cycles,...}] }
#   判据（goal.tsv SC-1-04）：total>=246 且 fail==0。
#
# 退出码: 0 = 选中用例全 pass；1 = 有 fail/unsupported；2 = 参数/环境错误。
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
cd "$ROOT" || exit 2
. utils/paths.sh

# 语料选择：显式 ACT_RTL_ELF_ROOT > 重链(4 KB 洞)语料 v4 > 稳定归档 v4 > 旧 v3(act-elfs4k)
# > ACT 原始布局（对照用）。
#
# 2026-12-07：`sail.json` 在 11-30 把 Svnapot 声明为 supported（I-550 / X-03-02），
#   `act-elfs4k`（2026-11-26 生成）里 `Sv_sv39_svnapot_not_supported_*` 的签名仍按
#   “N=1 ⇒ page fault” 写，用它跑会出一个假红。重生成语料 = `act-elfs-v4`（246 ELF），
#   归档在 `${ACT_RTL_ELF_STABLE:-$QY_REFS/tools/repos/act-elfs-v4}`，见同目录 README.md
#   §语料版本。`verification/testcases/**/*.elf` 被 .gitignore 忽略，所以语料只能落在仓外/仓内忽略目录。
if [ -z "${ACT_RTL_ELF_ROOT:-}" ]; then
    _stable=${ACT_RTL_ELF_STABLE:-$QY_REFS/tools/repos/act-elfs-v4}
    for _cand in "$ROOT/logs/act/work/act-elfs-v4" "$_stable" "$ROOT/logs/act/work/act-elfs4k"; do
        if [ -n "$(find "$_cand" -name '*.elf' -print -quit 2>/dev/null)" ]; then
            ACT_RTL_ELF_ROOT=$_cand
            break
        fi
    done
    ACT_RTL_ELF_ROOT=${ACT_RTL_ELF_ROOT:-$QY_ACT_REPO/work/openpif/openpif/elfs}
fi
ELF_ROOT=$ACT_RTL_ELF_ROOT
TOHOST_TARGET=${ACT_RTL_TOHOST_TARGET:-0x80001000}   # tohost 落点（默认 sysmap 段 0 的 IO 页）
# `ACT_OUT_DIR` 是 utils/act_run.sh 的变量名；两者都收，避免「传了不生效、静默落默认目录」
# 把另一棵树的结果写进共享证据目录（2026-11-27 实测：`bg_4052` 落到 logs/act/rtl）。
OUT=${ACT_RTL_OUT:-${ACT_OUT_DIR:-logs/act/rtl}}
JOBS=${ACT_RTL_JOBS:-8}
MAXC=${ACT_RTL_MAX_CYCLES:-2000000}
MAXCASES=${ACT_RTL_MAX_CASES:-0}
# 追加仿真 plusargs（如 `+i635` I-635 台账探针）；空格分隔，缺省不传（口径不变）。
PLUSARGS=${ACT_RTL_PLUSARGS:-}
FILTER=""
SEL_GROUPS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --elf-dir)   ELF_ROOT=$2; shift 2 ;;
        --out)       OUT=$2; shift 2 ;;
        --jobs)      JOBS=$2; shift 2 ;;
        --max-cycles) MAXC=$2; shift 2 ;;
        --max-cases) MAXCASES=$2; shift 2 ;;
        --filter)    FILTER=$2; shift 2 ;;
        --group)     SEL_GROUPS+=("$2"); shift 2 ;;
        -h|--help)   sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "[act-rtl] 未知参数: $1" >&2; exit 2 ;;
    esac
done

TC=${QY_TOOLCHAIN}/bin
NM="$TC/riscv64-unknown-elf-nm"
[ -x "$NM" ] || NM=$(command -v riscv64-unknown-elf-nm || true)
[ -n "$NM" ] && [ -x "$NM" ] || { echo "[act-rtl] 缺 riscv64-unknown-elf-nm" >&2; exit 2; }
[ -d "$ELF_ROOT" ] || { echo "[act-rtl] ELF 目录不存在: $ELF_ROOT" >&2; exit 2; }
command -v verilator >/dev/null || { echo "[act-rtl] verilator 不可用" >&2; exit 2; }

WORK="$OUT/work"
mkdir -p "$WORK/elfs" "$OUT/cases"

# ---- 启动时冻结口径（枚举 ELF 之前）：证据必须挂在同一棵 RTL 树上 -------------
# 运行期若有人在主树 merge/编辑，各例构建的是不同源码，pass/fail 不可信
# （2026-11-26 实测：run 期间 merge TS-23 => 49 例构建 %Error、pass 154->105）。
START_HEAD=$(git rev-parse HEAD 2>/dev/null || true)
START_FP=$(bash utils/rtl_fingerprint.sh 2>/dev/null || true)
# 仿真输入内容哈希（`I-343`）：判据用「内容是否变」而不是「HEAD 是否变过」；
# 跑批期间补台账/文档不该作废 25 分钟回归，改 RTL/TB 必须判失效。单一实现见 utils/sim_inputs_hash.py。
START_SIMH=$(python3 utils/sim_inputs_hash.py 2>/dev/null || true)
echo "[act-rtl] freeze: head=${START_HEAD:0:8} fp=${START_FP:0:8}"

# 每 run 独立构建目录：与其它回归共享 build dir 会互相顶掉 obj/指纹文件
BUILD_DIR="$WORK/build"

# ---- RTL 文件表（仿真视图：DC 黑盒桩换成行为模型）---------------------------
python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop \
    --out "$WORK/filelist.raw.f" >/dev/null || { echo "[act-rtl] gen_filelist 失败" >&2; exit 2; }
sed 's#^utils/synth/openpif_sram_model_stub.sv$#rtl/mem/openpif_sram_model.sv#' \
    "$WORK/filelist.raw.f" | grep '^rtl/' > "$WORK/rtl_files.f"
[ -s "$WORK/rtl_files.f" ] || { echo "[act-rtl] 空 RTL 文件表" >&2; exit 2; }
RTL_EXTRA=$(tr '\n' ' ' < "$WORK/rtl_files.f")

# ---- 选择 ELF ---------------------------------------------------------------
MAP="$WORK/selected.txt"
: > "$MAP"
while IFS= read -r f; do
    rel=${f#"$ELF_ROOT"/}
    if [ ${#SEL_GROUPS[@]} -gt 0 ]; then
        hit=0
        for g in "${SEL_GROUPS[@]}"; do case "$rel" in "$g"/*) hit=1 ;; esac; done
        [ "$hit" -eq 1 ] || continue
    fi
    if [ -n "$FILTER" ]; then
        case "$(basename "$f")" in $FILTER) ;; *) continue ;; esac
    fi
    echo "$rel" >> "$MAP"
done < <(find "$ELF_ROOT" -name '*.elf' | sort)
TOTAL_ALL=$(wc -l < "$MAP")
CORPUS_TOTAL=$(find "$ELF_ROOT" -name '*.elf' | wc -l)
[ "$TOTAL_ALL" -gt 0 ] || { echo "[act-rtl] 没有选中 ELF ($ELF_ROOT)" >&2; exit 2; }
if [ "$MAXCASES" -gt 0 ]; then
    head -n "$MAXCASES" "$MAP" > "$MAP.trim"; mv "$MAP.trim" "$MAP"
fi
TOTAL=$(wc -l < "$MAP")
echo "[act-rtl] selected $TOTAL / $TOTAL_ALL ELFs under $ELF_ROOT"

# ---- tohost 重定位（只改 auipc/addi 对；py3.6 兼容）------------------------
python3 - "$NM" "$ELF_ROOT" "$WORK/elfs" "$WORK" "$TOHOST_TARGET" <<'PY' || exit 2
import os, struct, subprocess, sys
from pathlib import Path
nm, root, dst, work = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4])
target = int(sys.argv[5], 0)
rel_list = [l.strip() for l in (work/'selected.txt').read_text().splitlines() if l.strip()]
index = []
for rel in rel_list:
    src = root/rel
    out = dst/rel
    out.parent.mkdir(parents=True, exist_ok=True)
    syms = subprocess.check_output([nm, str(src)]).decode('utf-8', 'replace')
    th = [int(l.split()[0], 16) for l in syms.splitlines()
          if len(l.split()) >= 3 and l.split()[-1] == 'tohost']
    if not th:
        index.append((rel, 'NO_TOHOST', 0, 0)); continue
    th = th[0]
    b = bytearray(src.read_bytes())
    e_phoff = struct.unpack_from('<Q', b, 0x20)[0]
    e_phentsize = struct.unpack_from('<H', b, 0x36)[0]
    e_phnum = struct.unpack_from('<H', b, 0x38)[0]
    hits = 0
    for i in range(e_phnum):
        off = e_phoff + i*e_phentsize
        p_type = struct.unpack_from('<I', b, off)[0]
        p_offset, p_vaddr, _p_paddr, p_filesz = struct.unpack_from('<QQQQ', b, off+8)
        if p_type != 1:
            continue
        for fo in range(p_offset, p_offset + p_filesz - 4, 4):
            v = p_vaddr + (fo - p_offset)
            w1 = struct.unpack_from('<I', b, fo)[0]
            w2 = struct.unpack_from('<I', b, fo+4)[0]
            if ((w1 & 0x7F) == 0x17 and ((w1 >> 7) & 0x1F) == 5 and
                    (w2 & 0x7F) == 0x13 and ((w2 >> 7) & 0x1F) == 5 and
                    ((w2 >> 15) & 0x1F) == 5):
                imm20 = (w1 >> 12) & 0xFFFFF
                imm12 = (w2 >> 20) & 0xFFF
                if imm20 & 0x80000:
                    imm20 -= 1 << 20
                if imm12 & 0x800:
                    imm12 -= 1 << 12
                if v + imm20 + imm12 == th:
                    delta = target - v
                    hi = (delta + 0x800) >> 12
                    lo = delta - (hi << 12)
                    nw1 = ((hi & 0xFFFFF) << 12) | (5 << 7) | 0x17
                    nw2 = ((lo & 0xFFF) << 20) | (5 << 15) | (5 << 7) | 0x13
                    struct.pack_into('<II', b, fo, nw1, nw2)
                    hits += 1
    if hits == 0:
        index.append((rel, 'NO_PATCH', 0, 0)); continue
    # 同步符号表：verification/tb/core 的 driver 在 ELF 有 `tohost` 符号时会**覆盖** +tohost=，
    # 所以把符号值也改到 IO 页，保证 TB 的监视地址与重定位后的代码一致。
    e_shoff = struct.unpack_from('<Q', b, 0x28)[0]
    e_shentsize = struct.unpack_from('<H', b, 0x3A)[0]
    e_shnum = struct.unpack_from('<H', b, 0x3C)[0]
    sym_hits = 0
    for si in range(e_shnum):
        so = e_shoff + si*e_shentsize
        if so + 64 > len(b):
            break
        if struct.unpack_from('<I', b, so + 4)[0] != 2:  # SHT_SYMTAB
            continue
        symoff = struct.unpack_from('<Q', b, so + 24)[0]
        symsize = struct.unpack_from('<Q', b, so + 32)[0]
        link = struct.unpack_from('<I', b, so + 40)[0]
        entsize = struct.unpack_from('<Q', b, so + 56)[0]
        if entsize == 0 or link >= e_shnum:
            continue
        sto = e_shoff + link*e_shentsize
        stroff = struct.unpack_from('<Q', b, sto + 24)[0]
        strsize = struct.unpack_from('<Q', b, sto + 32)[0]
        for k in range(0, symsize - entsize + 1, entsize):
            eo = symoff + k
            nameoff = struct.unpack_from('<I', b, eo)[0]
            if nameoff >= strsize:
                continue
            end = b.find(b'\0', stroff + nameoff)
            if end < 0:
                continue
            if bytes(b[stroff + nameoff:end]) == b'tohost':
                struct.pack_into('<Q', b, eo + 8, target)
                sym_hits += 1
    out.write_bytes(b)
    index.append((rel, 'OK', hits, sym_hits))
(work/'index.tsv').write_text('\n'.join('%s\t%s\t%d\t%d' % t for t in index) + '\n')
bad = [t for t in index if t[1] != 'OK']
print('[act-rtl] tohost relocation: %d ok, %d unsupported' % (len(index)-len(bad), len(bad)))
for t in bad[:10]:
    print('  unsupported:', t[0], t[1])
PY

# ---- 布局自检：代码本体必须避开 0x8000_1000（sysmap 段 0 的 IO/NC tohost 页）----
# 语料由 utils/act_generate.sh + verification/testcases/riscv/act4/link.rvtest4k.ld 生成；
# 旧布局（.text.rvtest 从 0x8000_000c 起，覆盖 0x8000_1000）会让 fence.i 自改码写进
# IO/NC 页而假 FAIL，那不是 RTL 错。默认硬拒（exit 2），仅作对照时显式放行。
if [ "${ACT_RTL_ALLOW_OLD_LAYOUT:-0}" != 1 ]; then
  first_elf=$(head -1 "$MAP")
  base=$(python3 - "$ELF_ROOT/$first_elf" <<'PY2' 2>/dev/null
import struct, sys
# 取 .text.rvtest 的 sh_addr（测试代码本体起点）；取不到时退回最低 LOAD 的 p_vaddr。
b = open(sys.argv[1], 'rb').read()
if b[:4] != b'\x7fELF':
    raise SystemExit(1)
e_shoff, = struct.unpack_from('<Q', b, 0x28)
e_shentsize, e_shnum, e_shstrndx = struct.unpack_from('<HHH', b, 0x3A)
base = None
if e_shnum and e_shstrndx < e_shnum:
    stroff, = struct.unpack_from('<Q', b, e_shoff + e_shstrndx * e_shentsize + 24)
    for i in range(e_shnum):
        o = e_shoff + i * e_shentsize
        name_off, = struct.unpack_from('<I', b, o)
        addr, = struct.unpack_from('<Q', b, o + 16)
        size, = struct.unpack_from('<Q', b, o + 32)
        end = b.find(b'\0', stroff + name_off)
        if end < 0:
            continue
        if bytes(b[stroff + name_off:end]) == b'.text.rvtest' and size:
            base = addr
            break
if base is None:
    e_phoff, = struct.unpack_from('<Q', b, 0x20)
    e_phentsize, e_phnum = struct.unpack_from('<HH', b, 0x36)
    for i in range(e_phnum):
        o = e_phoff + i * e_phentsize
        if struct.unpack_from('<I', b, o)[0] != 1:
            continue
        vaddr, = struct.unpack_from('<Q', b, o + 16)
        base = vaddr if base is None else min(base, vaddr)
print(hex(base) if base is not None else '0x0')
PY2
)
  if [ -n "$base" ] && [ "$base" != "0x0" ] && [ $((base)) -lt $((0x80002000)) ]; then
    echo "[act-rtl] ERROR: 语料布局偏旧（.text.rvtest 起于 $base，代码落进 0x8000_1000 的 IO/NC 页），" >&2
    echo "[act-rtl]        fence.i 类用例会假 FAIL（不是 RTL 错）。用 verification/testcases/riscv/act4/gen_relink4k.sh 生成重链语料，" >&2
    echo "[act-rtl]        或显式 ACT_RTL_ALLOW_OLD_LAYOUT=1 接受旧布局（仅作对照）。" >&2
    exit 2
  fi
fi

# ---- 逐例运行 ---------------------------------------------------------------
run_one() { # $1 = rel path
    local rel=$1 name logdir rc
    name=$(basename "$rel" .elf)
    logdir="$OUT/cases/${rel%.elf}"
    mkdir -p "$logdir"
    # run_core_rtl 内部每例清 result.json，故每例独占 logdir
    local -a extra_pa=()
    for pa in $PLUSARGS; do extra_pa+=(--plusarg "$pa"); done
    local -a trace_arg=() dump_arg=()
    [ "${ACT_RTL_TRACE:-0}" = "1" ] || trace_arg=(--no-trace)
    [ -n "${ACT_RTL_DUMP:-}" ] && dump_arg=(--dump "$ACT_RTL_DUMP")
    timeout "${ACT_RTL_CASE_TIMEOUT:-1800}" bash utils/run_core_rtl.sh \
        --elf "$WORK/elfs/$rel" --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
        --rtl-extra "$RTL_EXTRA" --plusarg +tohost=$TOHOST_TARGET "${extra_pa[@]}" \
        --max-cycles "$MAXC" "${trace_arg[@]}" "${dump_arg[@]}" --jobs "$JOBS" --log-dir "$logdir" --build-dir "$BUILD_DIR" \
        > "$logdir/runner.log" 2>&1
    echo "$? $rel" >> "$WORK/rc.txt"
}
export -f run_one
export WORK OUT RTL_EXTRA MAXC JOBS ACT_RTL_CASE_TIMEOUT TOHOST_TARGET BUILD_DIR START_HEAD START_FP START_SIMH PLUSARGS

# 首例串行：完成唯一一次 Verilator 构建，后续并行只复用 obj-<fp>。
FIRST=$(head -n 1 "$MAP")
echo "[act-rtl] warm-up build/run: $FIRST"
: > "$WORK/rc.txt"
run_one "$FIRST"
if [ "$TOTAL" -gt 1 ]; then
    tail -n +2 "$MAP" | xargs -r -P "$JOBS" -I{} bash -c 'run_one "$@"' _ {}
fi

# ---- 汇总 -------------------------------------------------------------------
python3 - "$OUT" "$WORK" "$CORPUS_TOTAL" "$ELF_ROOT" "$ROOT" "$TOHOST_TARGET" <<'PY' || exit 2
import json, os, subprocess, sys
from pathlib import Path
out, work, total_all, elf_root, repo = (Path(sys.argv[1]), Path(sys.argv[2]),
                                        int(sys.argv[3]), sys.argv[4], sys.argv[5])
tohost_target = sys.argv[6]

def sh(cmd, cwd=None):
    p = subprocess.run(cmd, shell=True, cwd=cwd, stdout=subprocess.PIPE,
                       stderr=subprocess.DEVNULL, universal_newlines=True)
    return p.stdout.strip() if p.returncode == 0 else ''

# 冻结口径：证据必须能追溯到具体 RTL 树（HEAD + 指纹，算法见 utils/rtl_fingerprint.sh）
git_head = sh('git rev-parse HEAD')
rtl_fp = sh('bash utils/rtl_fingerprint.sh')
start_head = os.environ.get('START_HEAD', '')
start_fp = os.environ.get('START_FP', '')
# 树在运行期被改过（有人在主树 merge/编辑）⇒ 各例构建用的是不同源码，pass/fail 不可信。
# 2026-11-26 实测：run 期间 merge TS-23，导致 49 例在构建阶段 %Error、pass 从 154 掉到 105。
rtl_fp_end = sh('bash utils/rtl_fingerprint.sh')
start_simh = os.environ.get('START_SIMH', '')
end_simh = sh('python3 utils/sim_inputs_hash.py')
tree_changed = bool((start_fp and rtl_fp_end and start_fp != rtl_fp_end) or
                    (start_simh and end_simh and start_simh != end_simh))
if tree_changed:
    print('[act-rtl] ERROR: 仿真输入在运行期变化 (simh %s->%s, fp %s->%s)：本次结果不可作为证据，'
          '请在冻结 worktree 上重跑。' % (start_simh[:8], end_simh[:8], start_fp[:8], rtl_fp_end[:8]))
elif start_head and git_head and start_head != git_head:
    print('[act-rtl] NOTE: HEAD 在运行期漂移 (%s->%s)，但 rtl/tb/testcases/model 内容未变 => 证据有效'
          % (start_head[:8], git_head[:8]))
elf_corpus_rev = sh('git rev-parse HEAD', cwd=elf_root) or ''
elf_corpus_dirty = bool(sh('git status --porcelain', cwd=elf_root))
rcs = {}
for ln in (work/'rc.txt').read_text().splitlines():
    p = ln.split(None, 1)
    if len(p) == 2:
        rcs[p[1]] = int(p[0])
index = {}
for ln in (work/'index.tsv').read_text().splitlines():
    p = ln.split('\t')
    if len(p) >= 3:
        index[p[0]] = (p[1], int(p[2]))
cases = []
for rel in sorted(rcs):
    name = Path(rel).stem
    logdir = out/'cases'/Path(rel).with_suffix('')
    status = 'fail'
    rj = logdir/'result.json'
    rec = {}
    if rj.is_file():
        try:
            rec = json.loads(rj.read_text())
        except Exception:
            rec = {}
    unsupported = index.get(rel, ('OK', 0))[0] != 'OK'
    if unsupported:
        status = 'unsupported'
    elif rcs[rel] == 124:
        status = 'timeout'
    elif rec.get('status') == 'pass':
        status = 'pass'
    cases.append({'name': name, 'path': rel, 'suite': str(Path(rel).parent),
                  'status': status, 'cycles': rec.get('cycles'),
                  'retired': rec.get('retired'), 'tohost': rec.get('tohost_hex'),
                  'rc': rcs[rel]})
npass = sum(1 for c in cases if c['status'] == 'pass')
nfail = sum(1 for c in cases if c['status'] in ('fail', 'timeout'))
nuns = sum(1 for c in cases if c['status'] == 'unsupported')


def bucket(sel):
    b = {'total': 0, 'pass': 0, 'fail': 0, 'unsupported': 0, 'cases': []}
    for c in cases:
        if not sel(c):
            continue
        b['total'] += 1
        b[c['status']] = b.get(c['status'], 0) + 1
        b['cases'].append(c['name'])
    return b


# sv39 分桶：ACT4 的 Sv/Svade/Svbare 组（名字里带 sv39）
sv39 = bucket(lambda c: 'sv39' in c['path'].lower())
pmp = bucket(lambda c: c['path'].startswith('priv/PMP/'))
rv64i_m = bucket(lambda c: c['path'].startswith('rv64i/I/') or
                 c['path'].startswith('rv64i/M/'))
summary = {'dut': 'rtl', 'generated_at': __import__('datetime').datetime.now().astimezone().isoformat(timespec='seconds'),
           'git_head': git_head, 'rtl_fingerprint': rtl_fp, 'tohost_target': tohost_target,
           'elf_root': elf_root, 'elf_corpus_rev': elf_corpus_rev,
           'elf_corpus_dirty': elf_corpus_dirty,
           'rtl_fingerprint_start': start_fp, 'rtl_head_start': start_head,
           'rtl_fingerprint_end': rtl_fp_end, 'tree_changed_during_run': tree_changed,
           'sim_inputs_hash_start': start_simh, 'sim_inputs_hash_end': end_simh,
           'total': len(cases), 'pass': npass, 'fail': nfail,
           'unsupported': nuns, 'corpus_total': total_all,
           'full_corpus': (len(cases) >= 246 and total_all >= 246),
           'sv39': sv39, 'pmp': pmp, 'rv64i_m': rv64i_m, 'cases': cases}
latest = out/'latest'
latest.mkdir(parents=True, exist_ok=True)
(latest/'summary.json').write_text(json.dumps(summary, ensure_ascii=False, indent=2) + '\n')
print('[act-rtl] total=%d pass=%d fail=%d unsupported=%d full_corpus=%s -> %s' %
      (len(cases), npass, nfail, nuns, summary['full_corpus'], latest/'summary.json'))
# 3 = 树在运行期变化（结果不可信）；2 = 全绿但树变了也要区分出来
sys.exit(3 if tree_changed else (0 if (nfail == 0 and nuns == 0) else 1))
PY
