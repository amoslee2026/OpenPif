#!/usr/bin/env bash
# vcs_compile.sh — OPENPIF 全树 VCS 编译（远端节点 + LSF bsub），产出 SC-1-07 证据。
#
# 用法:
#   bash utils/vcs_compile.sh                # 全树 RTL（top=openpif_core_top）
#   bash utils/vcs_compile.sh --top <mod>    # 换顶层
#   bash utils/vcs_compile.sh --no-submit    # 只生成 filelist/job.sh，不提交
#
# 环境变量:
#   默认不需要设置任何环境变量即可运行（`VCS_OPTS` 缺省为空，脚本内部按
#   `${VCS_OPTS:-}` 展开，不会因 `set -u` 报 unbound variable）。
#   需要一次列全错误时：`VCS_OPTS="+error+500" bash utils/vcs_compile.sh`
#   （该值在生成 job.sh 时展开并随作业带到 远端节点）。
#
# 视图:
#   文件表由 utils/synth/gen_filelist.py 生成（唯一来源，包序 + SRAM wrapper），
#   然后把它替换 DC 黑盒桩 `utils/synth/openpif_sram_model_stub.sv` 的行为级
#   仿真模型 `rtl/mem/openpif_sram_model.sv`：VCS 编译验的是仿真树，不是 DC 桩。
#
# 判据（SC-1-07）:
#   logs/vcs_compile/latest/rc == 0 且 logs/vcs_compile/latest/compile.log 无 `Error-`，
#   且**告警分诊无高危项**：`utils/vcs_warncheck.sh` 的结果落在
#   `logs/vcs_compile/latest/warncheck.md`，`WARNCHECK=PASS` 才算绿。
#   绝大多数 warning 不算失败；但 `fatal` 级告警（ICPD/IPDW/INAV/PCWM*/XMRE/SE…）代表
#   "编译通过、语义已错"。I-129（2026-11-24）就是 rc=0 下 IPDW+INAV+PCWM-W 让
#   `csr_mxstatus` 变成 1 bit 隐式网 ⇒ `MX.MM=X` ⇒ VCS 上 hello_world/plic_int 停摆。
#   已确认无损的个别告警在 `utils/vcs_warn_allow.txt` 里**逐条登记放行**（带理由）；
#   `WARN_STRICT=1` 把 suspicious 级也计入失败。
#
# 退出码: 0 = 编译通过且无非放行高危告警；1 = 编译失败/有高危告警；2 = 用法；
#         3 = 环境/提交失败。
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
[ -f "$SELF" ] || SELF=$0
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
. utils/paths.sh

HOST=${VCS_HOST:-${EDA_NODE:-远端节点}}
QUEUE=${QUEUE:-rhel8}
N=${N:-4}
MEM=${MEM:-8000}
TOP=${TOP:-openpif_core_top}
TS=$(date +%Y%m%dT%H%M%SZ)
OUT=${OUT:-logs/vcs_compile/run-$TS}
LATEST=logs/vcs_compile/latest
SUBMIT=1

while [ $# -gt 0 ]; do
    case "$1" in
        --top)       TOP=$2; shift 2 ;;
        --out)       OUT=$2; shift 2 ;;
        --no-submit) SUBMIT=0; shift ;;
        -h|--help)   sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "[vcs_compile] 未知参数: $1" >&2; exit 2 ;;
    esac
done

log(){ printf '[vcs_compile] %s\n' "$*" >&2; }
mkdir -p "$OUT" "$LATEST"

# ---- 文件表（仿真视图）------------------------------------------------------
python3 utils/synth/gen_filelist.py --top "$TOP" --sram-view flop --out "$OUT/filelist.raw.f" \
    || { log "gen_filelist failed"; exit 3; }
awk '
  /openpif_sram_model_stub\.sv/ { print "rtl/mem/openpif_sram_model.sv"; next }
  { print }
' "$OUT/filelist.raw.f" > "$OUT/filelist.f"
# 保留行为模型时，禁止同时出现 _bb / 行为模型的重复定义
if grep -q 'openpif_sram_model_stub\.sv' "$OUT/filelist.f"; then
    log "filelist still references DC stub"; exit 3
fi
log "filelist: $(grep -c '^rtl/' "$OUT/filelist.f") rtl files, top=$TOP"

# ---- 作业脚本 ---------------------------------------------------------------
cat > "$OUT/job.sh" <<EOF
#!/bin/bash
set -uo pipefail
source /eda_tools/bashrc_sample || { echo '[eda] bashrc_sample failed'; exit 90; }
module load vcs/V-2023.12-SP2 || { echo '[eda] module load failed: vcs/V-2023.12-SP2'; exit 90; }
command -v vcs >/dev/null || { echo '[eda] vcs not in PATH'; exit 91; }
echo "[job] host=\$(hostname) pwd=\$(pwd) user=\$(id -un)"
echo "[job] vcs: \$(vcs -ID 2>&1 | head -1)"
vcs -full64 -sverilog -timescale=1ns/1ps -f filelist.f -top $TOP -c ${VCS_OPTS:-} -Mdir "\${VCS_MDIR:-csrc}" -l compile.log
rc=\$?
echo "\$rc" > rc
echo "[job] vcs rc=\$rc"
exit 0
EOF
chmod +x "$OUT/job.sh"

if [ "$SUBMIT" -eq 0 ]; then
    log "no-submit: run $OUT/job.sh on $HOST with this filelist"
    exit 0
fi

# ---- 本地后端（I-533，2026-11-29）-------------------------------------------
# 背景：站点 ssh 被封（`I-529`/`I-531`）时 `main_advance` 的 VCS 前置会把整条落地链卡死；
# 而 `docs/eda_resource.md` 明确"仿真用本机 stock VCS + 本机 SCL（27010@127.0.0.1）"。
# 所以支持 `VCS_BACKEND=local`：不起 bsub、不走 rsync，直接在 repo 根用本机 vcs 编译。
# 判据不变：`compile.log` 里 Error-=0（由调用方解析，与远端路径同口径）。
if [ "${VCS_BACKEND:-remote}" = local ]; then
  LOCDIR=${VCS_LOCAL_ROOT:-${TMPDIR:-/tmp}/OpenPif/vcs-local-$TS-$$}
  mkdir -p "$LOCDIR" || { log "cannot mkdir $LOCDIR"; exit 3; }
  cp -f "$OUT/filelist.f" "$LOCDIR/filelist.f" || { log "copy filelist failed"; exit 3; }
  sed -e 's|^source /eda_tools/bashrc_sample.*|:|' \
      -e 's|^module load vcs/.*|:|' \
      -e 's|^command -v vcs >/dev/null|export PATH=${VCS_BIN_DIR:-${OPENPIF_EDA_HOME:-$HOME/edaTools}/bin}:$PATH; command -v vcs >/dev/null|' \
      -e "s|-f filelist.f|-f $LOCDIR/filelist.f|" \
      "$OUT/job.sh" > "$LOCDIR/job.sh"
  chmod +x "$LOCDIR/job.sh"
  # 本机 SCL（docs/eda_resource.md）：VCS/FC 走 27010@127.0.0.1；远端才用站点 FlexLM
  export LM_LICENSE_FILE="${VCS_LOCAL_LICENSE:-27010@127.0.0.1}"
  export SNPSLMD_LICENSE_FILE="$LM_LICENSE_FILE"
  log "local backend: dir=$LOCDIR vcs=$(command -v vcs 2>/dev/null || echo "${VCS_BIN_DIR:-${OPENPIF_EDA_HOME:-$HOME/edaTools}/bin}/vcs")"
  # filelist 里的路径是 repo-relative ⇒ 以 repo 根为 cwd
  # VCS 的 csrc 默认落 cwd（repo 根）；显式 -Mdir 把中间产物收进 LOCDIR，避免根污染
  ( cd "$ROOT" && TOP="$TOP" VCS_OPTS="${VCS_OPTS:-}" VCS_MDIR="$LOCDIR/csrc" bash "$LOCDIR/job.sh" ) > "$OUT/lsf.out" 2>&1
  # job.sh 的 cwd 是 repo 根（filelist 里是 repo-relative 路径）⇒ compile.log/rc 落在根目录，要挪走
  mv -f "$ROOT/compile.log" "$OUT/compile.log" 2>/dev/null || cp -f "$LOCDIR/compile.log" "$OUT/compile.log" 2>/dev/null || true
  mv -f "$ROOT/rc" "$OUT/rc" 2>/dev/null || cp -f "$LOCDIR/rc" "$OUT/rc" 2>/dev/null || true
  echo local > "$OUT/job_id"
  rc=$(cat "$OUT/rc" 2>/dev/null || echo 1)
  errs=$(grep -cE 'Error-\[' "$OUT/compile.log" 2>/dev/null || true); errs=${errs:-0}
  echo "Error-=$errs" >&2
  log "local compile rc=$rc Error-=$errs (log: $OUT/compile.log)"
  # 与远端同口径：把判据行写进 OUT，供 main_advance 的 `rg 'Error-=0'` 解析
  if [ "$errs" = 0 ] && [ "$rc" = 0 ]; then
    printf 'Error-=0\n' >> "$OUT/summary.txt"
    exit 0
  fi
  printf 'Error-=%s rc=%s\n' "$errs" "$rc" >> "$OUT/summary.txt"
  exit 1
fi

# ---- 远端同步 ---------------------------------------------------------------
REMOTE_HOME=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" 'echo $HOME' 2>/dev/null || true)
[ -z "$REMOTE_HOME" ] && { log "cannot resolve remote HOME on $HOST"; exit 3; }
RREL=${VCS_RROOT:-Thead/openpif/vcs/compile-$TS-$$}
# 绝对路径支持（2026-11-28：远端节点 /home 写满 ⇒ 改用 ${EDA_WORKROOT} 这类可写挂载）
case "$RREL" in /*) RABS=$RREL ;; *) RABS=$REMOTE_HOME/$RREL ;; esac
# @spec-why 远端节点 /home（9.5 TB 共享池）已 100% 满：落到那里的编译会 ENOSPC 阻塞，
#   而症状被下面统一的 "ssh $HOST failed" 掩盖（2026-11-28 实测 main_advance 因此 REJECT）。
#   缺省根仍在 $HOME 下（兼容老流程），但显式拒绝 /home 目标，除非 VCS_ALLOW_HOME_ROOT=1。
if [ "${VCS_ALLOW_HOME_ROOT:-0}" != "1" ]; then
    case "$RABS" in
        */home/*|/home/*)
            log "REFUSE: 远端根 $RABS 在 /home 下（该池 100% 满，会 ENOSPC）。改用 VCS_RROOT=${EDA_WORKROOT:-$HOME/eda/<EDA_USER>}/${EDA_PROJ_DIR:?set EDA_PROJ_DIR}/vcs/<tag>"
            exit 4 ;;
    esac
fi
log "sync -> $HOST:$RREL"
# SC-1-07 必须是**干净**编译：远端目录若已存在，VCS 会走增量（recompiling module…）
# 并把 rc 报成 0，形成假绿。这里显式拒绝复用。
if ssh "$HOST" "test -e '$RABS'" 2>/dev/null; then
    log "remote dir already exists: $RABS (refusing incremental compile; set VCS_RROOT to a new path)"
    exit 3
fi
ssh "$HOST" "mkdir -p '$RABS/rtl' '$RABS/utils/synth'" >/dev/null 2>&1 \
    || { log "ssh $HOST failed"; exit 3; }
rsync -a --delete --exclude 'temp/' rtl/ "$HOST:$RABS/rtl/" >/dev/null \
    || { log "rsync rtl failed"; exit 3; }
# 文件表里的路径是 repo-relative（rtl/...），所以远端以 RABS 为 cwd。
rsync -a "$OUT/filelist.f" "$HOST:$RABS/filelist.f" >/dev/null || { log "rsync filelist failed"; exit 3; }
rsync -a "$OUT/job.sh" "$HOST:$RABS/job.sh" >/dev/null || { log "rsync job.sh failed"; exit 3; }
rsync -a utils/synth/ "$HOST:$RABS/utils/synth/" >/dev/null 2>&1 || true

# ---- LSF 提交 ---------------------------------------------------------------
jid=$(ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bsub -q $QUEUE -n $N -R 'span[hosts=1]' -R 'rusage[mem=$MEM]' -cwd $RABS -J qy_vcs_compile ./job.sh" 2>&1 \
      | sed -n 's/Job <\([0-9]*\)>.*/\1/p')
[ -z "$jid" ] && { log "bsub failed"; exit 3; }
log "job $jid submitted (queue=$QUEUE n=$N mem=$MEM)"
echo "$jid" > "$OUT/job_id"

# ---- 等待（不 bkill 别人的作业；只等自己的 jid）-----------------------------
state(){ ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -noheader $jid 2>/dev/null | awk '{print \$3}'" 2>/dev/null; }
start=$(date +%s)
while :; do
    st=$(state)
    case "$st" in
        ""|DONE|EXIT) break ;;
        RUN|PEND|PSUSP|USUSP|SSUSP) ;;
        *) log "job state: $st" ;;
    esac
    now=$(date +%s)
    [ $((now - start)) -gt "${TIMEOUT:-3600}" ] && { log "timeout waiting job $jid"; break; }
    sleep 15
done
ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bhist -l $jid" > "$OUT/job_$jid.hist" 2>/dev/null || true

# ---- 回收证据 ---------------------------------------------------------------
rsync -a "$HOST:$RABS/compile.log" "$OUT/compile.log" >/dev/null 2>&1 || true
rsync -a "$HOST:$RABS/rc" "$OUT/rc" >/dev/null 2>&1 || true
if [ ! -f "$OUT/rc" ]; then
    echo 1 > "$OUT/rc"
    echo "[vcs_compile] job $jid produced no rc; recorded 1" >> "$OUT/compile.log" 2>/dev/null || true
fi

# latest 同步（rc / compile.log / filelist / job 记录）
rsync -a --delete "$OUT/" "$LATEST/" >/dev/null 2>&1 || cp -f "$OUT"/* "$LATEST/" 2>/dev/null || true

rc=$(cat "$LATEST/rc" 2>/dev/null || echo 1)
errs=$(grep -c 'Error-' "$LATEST/compile.log" 2>/dev/null || true)
errs=${errs:-0}
log "rc=$rc Error-=$errs log=$LATEST/compile.log"

# ---- 告警分诊（rc=0 也跑）：fatal 级告警在 rc=0 下同样判失败 ----------------
# 覆盖 `Warning-[IPDW]/[INAV]/[PCWM*]/[ICPD]/[XMRE]/[SE]` 这类"编译通过、语义已错"
# 的告警；suspicious 只报告（WARN_STRICT=1 才计入）。报告 $LATEST/warncheck.md，
# 放行清单 utils/vcs_warn_allow.txt。
warn_rc=0
if [ -f "$LATEST/compile.log" ] && [ -f utils/vcs_warncheck.sh ]; then
    bash utils/vcs_warncheck.sh --log "$LATEST/compile.log" --out "$LATEST/warncheck.md" \
        ${WARN_STRICT:+--strict}
    warn_rc=$?
    log "warncheck rc=$warn_rc report=$LATEST/warncheck.md"
fi
[ "$rc" = "0" ] && [ "$errs" = "0" ] && [ "$warn_rc" = "0" ] && exit 0
exit 1
