#!/usr/bin/env bash
# vcs_run19.sh — 用 official TB 在 远端节点 上跑 VCS 多例（**任意 RTL 树**，不动仓库 rtl/）。
#
# 用途：把"改 RTL 前先在旁边验证"这条路固化。典型场景
#   1) 有人改了别处的 RTL（或你自己不便提交），想先看 VCS 全量例会不会翻绿/翻红；
#   2) 复现 VCS 与 Verilator 的差异，需要带探针 TB 与逐例日志；
#   3) 只重跑某几例（`--cases hello_world,plic_int`）。
# 与 `utils/run_vendor_tb.sh` 的分工：后者是**仓库树**的官方判据通道（含 全量例编译、
# 汇总、VCS_VS_VERILATOR 对比）；本脚本是**实验**通道，`--rtl` 可指向任意副本，产物落
# `logs/dbg/vcs_run19-<ts>/`，不进 latest，也不改动 `logs/vendor_tb/`。
#
# 用法:
#   bash utils/dbg/vcs_run19.sh                                  # 仓库 rtl，全部 17 个可跑用例
#   bash utils/dbg/vcs_run19.sh --cases hello_world,plic_int      # 只跑两例
#   bash utils/dbg/vcs_run19.sh --rtl temp/dbgRS2/vtree/rtl       # 指向打过补丁的副本
#   bash utils/dbg/vcs_run19.sh --probe --cases hello_world \
#        --win-lo 2700 --win-hi 2790 --win2-lo 5000 --win2-hi 5008 # 带控制面探针
#   bash utils/dbg/vcs_run19.sh --jobs 8 --max-cycles 2000000 --keep   # 保留远端目录
#
# 前置:
#   * `--cases` 里的用例必须有镜像 `logs/vendor_tb/build/<case>/<case>.hex`
#     （没有就先 `bash utils/run_vendor_tb.sh --local --cases <case>` 编出来）。
#   * `--rtl` 目录必须是 `rtl/` 的**镜像**（同名同相对路径）；文件表仍由
#     `utils/synth/gen_filelist.py` 从仓库生成（保持包序与 SRAM flop 视图），
#     逐条核对目标目录里都在，缺文件直接报错（不静默少编）。
#
# 产物（`--out`，默认 logs/dbg/vcs_run19-<ts>/）:
#   filelist.f / img/ / verification/tb/ / job.sh / compile.log / compile_rc / run/<case>/sim.log
#   summary.txt（逐例 RESULT 行 + PASS/FAIL 计数）
# 退出码: 0 = 全部 PASS；1 = 有 FAIL；2 = 用法；3 = 环境/提交/编译失败。
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
. utils/paths.sh

HOST=${DBG_HOST:-${EDA_NODE:-远端节点}}
QUEUE=${DBG_QUEUE:-rhel8}
NCPU=${DBG_NCPU:-8}
MEM=${DBG_MEM:-12000}
JOBS=${DBG_JOBS:-8}
MAXC=${DBG_MAX_CYCLES:-2000000}
RTL=rtl
TB=verification/tb/vendor/tb_vendor_core.sv
TS=$(date +%Y%m%dT%H%M%SZ)
OUT=${DBG_OUT:-logs/dbg/vcs_run19-$TS}
PROBE=0
KEEP=0
NO_WAIT=0
CASES=""
PROBE_ARGS=""

ALL_CASES="max_power_novec dynamic_freq ISA_AMO smoke_bus ISA_THEAD cache_op ISA_FP ISA_IMAC coremark didt_wfi_novec hello_world MMU csr ISA_BARRIER plic_int didt_nop_novec sleep"

log(){ printf '[dbg-run19] %s\n' "$*" >&2; }

while [ $# -gt 0 ]; do
    case "$1" in
        --rtl)        RTL=$2; shift 2 ;;
        --tb)         TB=$2; shift 2 ;;
        --cases)      CASES=$2; shift 2 ;;
        --jobs)       JOBS=$2; shift 2 ;;
        --max-cycles) MAXC=$2; shift 2 ;;
        --host)       HOST=$2; shift 2 ;;
        --out)        OUT=$2; shift 2 ;;
        --probe)      PROBE=1; shift ;;
        --win-lo)     PROBE_ARGS="$PROBE_ARGS +win_lo=$2"; shift 2 ;;
        --win-hi)     PROBE_ARGS="$PROBE_ARGS +win_hi=$2"; shift 2 ;;
        --win2-lo)    PROBE_ARGS="$PROBE_ARGS +win2_lo=$2"; shift 2 ;;
        --win2-hi)    PROBE_ARGS="$PROBE_ARGS +win2_hi=$2"; shift 2 ;;
        --keep)       KEEP=1; shift ;;
        --no-wait)    NO_WAIT=1; shift ;;
        -h|--help)    sed -n '2,40p' "$0"; exit 0 ;;
        *)            log "未知参数: $1"; exit 2 ;;
    esac
done

[ -d "$RTL" ] || { log "--rtl 目录不存在: $RTL"; exit 2; }
CASES=${CASES:-$ALL_CASES}
CASES=${CASES//,/ }   # 允许 `--cases a,b` 与 `--cases "a b"` 两种写法
mkdir -p "$OUT" "$OUT/img" "$OUT/tb"

# ---- 1) 文件表：仓库唯一生成器，逐条核对目标树 ----------------
# I-638：必须带 `--include-debug` —— 官方 TB（`verification/tb/probe.sv`，总是随
# `verification/tb/vendor/tb_vendor_core.sv` 一起编）引用 `openpif_dm_pkg` 的
# `IR_DMI`/`DMI_OP_*`；不带该开关的文件表里没有 `rtl/debug/openpif_dm_pkg.sv`，
# VCS 会报 `Error-[SV-LCM-PND] Package not defined` ⇒ 17 例全 NO-RESULT（假红）。
# 官方通道 `utils/run_vendor_tb.sh` 一直是带 `--include-debug` 的（同一口径）。
python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop --include-debug \
    --out "$OUT/filelist.raw.f" > "$OUT/gen_filelist.log" 2>&1 \
    || { log "gen_filelist 失败：见 $OUT/gen_filelist.log"; exit 3; }
awk '/openpif_sram_model_stub\.sv/ { print "rtl/mem/openpif_sram_model.sv"; next } { print }' \
    "$OUT/filelist.raw.f" > "$OUT/filelist.f"
[ -s "$OUT/filelist.f" ] || { log "filelist 为空"; exit 3; }
missing=0
while read -r f; do
    case "$f" in
        rtl/*) ;;
        *) continue ;;
    esac
    rel=${f#rtl/}
    [ -f "$RTL/$rel" ] || { log "目标树缺文件: $RTL/$rel"; missing=$((missing+1)); }
done < "$OUT/filelist.f"
[ "$missing" -eq 0 ] || { log "$RTL 不是 rtl/ 的镜像（缺 $missing 个文件）"; exit 2; }

# ---- 2) TB（可选：注入控制面探针）-----------------------------
if [ "$PROBE" -eq 1 ]; then
    PROBE_ARGS="+rs_probe2 $PROBE_ARGS"
    python3 utils/dbg/probe_tb.py --tb "$TB" --out "$OUT/tb/probe.sv" \
        || { log "probe_tb 注入失败"; exit 3; }
    TB_REMOTE=tb/probe.sv
    log "探针 TB：$OUT/tb/probe.sv（extra:$PROBE_ARGS）"
else
    cp "$TB" "$OUT/tb/probe.sv"
    TB_REMOTE=tb/probe.sv
fi
cp verification/tb/vendor/vendor_axi_ram.sv "$OUT/tb/" 2>/dev/null || true

# ---- 3) 镜像：逐例 hex -------------------------------
for c in $CASES; do
    h=logs/vendor_tb/build/$c/$c.hex
    [ -f "$h" ] || { log "缺少镜像 $h —— 先跑 bash utils/run_vendor_tb.sh --local --cases $c"; exit 2; }
    cp "$h" "$OUT/img/$c.hex"
done
printf '%s\n' $CASES > "$OUT/cases.txt"

# ---- 4) 远端作业脚本（一次编译 + 并行跑）----------------------
cat > "$OUT/job.sh" <<EOS
#!/bin/bash
set -u
cd "\$(dirname "\$0")" || exit 1
source /eda_tools/bashrc_sample >/dev/null 2>&1
module load vcs/V-2023.12-SP2 >/dev/null 2>&1
# VCS 视图：存储模型的 initial 预置与 always_ff 冲突（ICPD）→ 只在远端副本降级
for f in rtl/mem/*.sv; do [ -f "\$f" ] && sed -i 's/\balways_ff\b/always/g' "\$f"; done
vcs -sverilog -full64 -timescale=1ns/1ps -lca -debug_access+pp +define+SIM \\
    +nospecify +notimingchecks +lint=TFIPC-L \\
    -f filelist.f $TB_REMOTE tb/official/vendor_axi_ram.sv \\
    -top tb_vendor_core -o simv -l compile.log
echo \$? > compile_rc
[ "\$(cat compile_rc)" = "0" ] || exit 0
printf '%s\n' $CASES | xargs -P $JOBS -I{} bash -c '
  c={}
  mkdir -p run/\$c
  cd run/\$c || exit 1
  extra=""
  case "  plic_int " in *" \$c "*) extra="\$extra +plic_src=16 +plic_delay=200";; esac
  case " plic_int sleep " in *" \$c "*) extra="\$extra +require_claim=1";; esac
  ../../simv +vcs+initreg+0 +case=\$c +hex=../../img/\$c.hex +report=run_case.report \\
      +print=print.log +max_cycles=$MAXC \$extra > sim.log 2>&1
'
echo DONE > done.flag
EOS
# 探针 plusarg 只在带探针时注入（写进 job.sh 的 run 行）
if [ "$PROBE" -eq 1 ]; then
    sed -i "s#+max_cycles=$MAXC #+max_cycles=$MAXC $PROBE_ARGS#" "$OUT/job.sh"
fi
chmod +x "$OUT/job.sh"

# ---- 5) 同步 + 提交 --------------------------------
RREL=${DBG_RROOT:-Thead/openpif/dbg-run19-$TS}
RABS=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" 'echo $HOME' 2>/dev/null)/$RREL
[ "$RABS" != "/$RREL" ] || { log "ssh $HOST 不可达"; exit 3; }
if ssh "$HOST" "test -e '$RABS'" 2>/dev/null; then
    log "远端目录已存在（拒绝增量编译）: $RABS"; exit 3
fi
ssh "$HOST" "mkdir -p '$RABS'" >/dev/null 2>&1 || { log "ssh mkdir 失败"; exit 3; }
rsync -a --delete "$RTL/" "$HOST:$RABS/rtl/"      >/dev/null || { log "rsync rtl 失败"; exit 3; }
rsync -a verification/tb/vendor/ "$HOST:$RABS/tb/official/"  >/dev/null 2>&1 || true
rsync -a "$OUT/tb/probe.sv" "$OUT/tb/vendor_axi_ram.sv" "$HOST:$RABS/tb/" >/dev/null || { log "rsync tb 失败"; exit 3; }
rsync -a "$OUT/filelist.f" "$OUT/cases.txt" "$OUT/job.sh" "$HOST:$RABS/" >/dev/null || { log "rsync 证据失败"; exit 3; }
rsync -a "$OUT/img/" "$HOST:$RABS/img/" >/dev/null || { log "rsync img 失败"; exit 3; }

jid=$(ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bsub -q $QUEUE -n $NCPU -R 'span[hosts=1]' -R 'rusage[mem=$MEM]' -cwd $RABS -J qy_dbg19 -o $RABS/job.out -e $RABS/job.err ./job.sh" 2>&1 \
      | sed -n 's/Job <\([0-9]*\)>.*/\1/p')
[ -n "$jid" ] || { log "bsub 失败"; exit 3; }
log "job $jid 已提交（$HOST:$RREL, jobs=$JOBS max_cycles=$MAXC）"
echo "$jid" > "$OUT/job_id"
if [ "$NO_WAIT" -eq 1 ]; then
    log "--no-wait：远端目录 $HOST:$RREL"
    exit 0
fi

start=$(date +%s)
while :; do
    st=$(ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -noheader $jid 2>/dev/null | awk '{print \$3}'" 2>/dev/null)
    case "$st" in ""|DONE|EXIT) break ;; esac
    [ $(( $(date +%s) - start )) -gt "${DBG_TIMEOUT:-3600}" ] && { log "等待超时"; break; }
    sleep 15
done
sleep 3
rsync -a "$HOST:$RABS/compile.log" "$HOST:$RABS/compile_rc" "$HOST:$RABS/job.out" "$OUT/" >/dev/null 2>&1 || true
rsync -a --delete "$HOST:$RABS/run/" "$OUT/run/" >/dev/null 2>&1 || true
if [ "$KEEP" -eq 0 ]; then
    log "远端目录保留在 $HOST:$RREL（清理请自行 rm；本脚本不删远端）"
fi

# ---- 6) 汇总 --------------------------------------
npass=0; nfail=0; nnone=0
: > "$OUT/summary.txt"
for c in $CASES; do
    line=$(grep -oE "RESULT $c (PASS|FAIL|BLOCKED) [0-9]+" "$OUT/run/$c/sim.log" 2>/dev/null | tail -1 || true)
    if [ -z "$line" ]; then
        note=""
        if grep -qE "Assertion failed" "$OUT/run/$c/sim.log" 2>/dev/null; then
            note="RTL assert: $(grep -oE 'Assertion failed.*' "$OUT/run/$c/sim.log" | head -1 | cut -c1-140)"
        fi
        printf '%-26s %-8s %s\n' "$c" "NO-RESULT" "$note" >> "$OUT/summary.txt"
        nnone=$((nnone+1)); continue
    fi
    st=$(echo "$line" | awk '{print $3}')
    cy=$(echo "$line" | awk '{print $4}')
    reason=$(grep -oE "^REASON .*" "$OUT/run/$c/sim.log" 2>/dev/null | tail -1 | cut -c8-100 || true)
    printf '%-26s %-6s %8s  %s\n' "$c" "$st" "$cy" "$reason" >> "$OUT/summary.txt"
    [ "$st" = "PASS" ] && npass=$((npass+1)) || nfail=$((nfail+1))
done
log "PASS=$npass FAIL=$nfail NO-RESULT=$nnone -> $OUT/summary.txt"
sed -n '1,40p' "$OUT/summary.txt" >&2
[ "$nfail" -eq 0 ] && [ "$nnone" -eq 0 ] && exit 0
exit 1
