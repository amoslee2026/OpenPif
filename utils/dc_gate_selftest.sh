#!/usr/bin/env bash
# dc_gate_selftest.sh — utils/dc_run.sh 的槽位闸门自检（三条回归，秒级）
#
# 为什么存在：`dc_run.sh` 曾在 2026-11-29 把**命令替换子 shell 的 pid**写进槽位 info
# （`${BASHPID}` + `slot=$(acquire)`）⇒ 该 pid 在 acquire 返回时就死了 ⇒ 任何 agent
# 下一轮都判 dead_owner → 立刻 steal（实测：MMUio 的槽位 8 s 后被 FegpEval 抢走，
# 两个作业并行提交）。本脚本把「真属主不被抢」与「死属主可回收」两件互相矛盾的要求
# 都钉成可执行判据。
#
# 用法: bash utils/dc_gate_selftest.sh
# 退出码: 0 = 三条全 PASS；1 = 有 FAIL。
# 隔离：全程用 mktemp 下的私有 DC_SLOT_ROOT/DC_SLOT_LOG，不动 /tmp/openpif_dc_slots
#       与仓内 logs/synth/dc_slots.log；DC_POLL_SEC=1 把轮询压到秒级。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 默认测仓内 utils/dc_run.sh；DC_GATE_SH=<path> 可对**另一版本**跑同一套判据（A/B 回归）
RUN=${DC_GATE_SH:-$ROOT/utils/dc_run.sh}
[ -f "$RUN" ] || { echo "missing $RUN" >&2; exit 2; }
T=$(mktemp -d "${TMPDIR:-/tmp}/dggate.XXXXXX") || exit 2
# DEAD_GRACE 压到 1 s：生产值 120 s（跨 pid namespace 下 `ps -p` 看不到活属主，
# 必须叠加心跳陈旧才允许回收）。测试里压小它，只为让「死属主可回收」在秒级可验；
# 「活属主永不抢占」由第 4 条用**伪造的不可见 pid + 新鲜心跳**单独钉住。
export DC_SLOT_ROOT="$T/slots" DC_SLOT_LOG="$T/log" DC_POLL_SEC=1
mkdir -p "$DC_SLOT_ROOT"
LOG="$DC_SLOT_LOG"
FAIL=0
ok(){ printf 'PASS  %s\n' "$*"; }
bad(){ printf 'FAIL  %s\n' "$*"; FAIL=1; }
# info 的 pid 行（无文件时为空）
ipid(){ sed -n 2p "$DC_SLOT_ROOT/$1/info" 2>/dev/null; }
# 只数**活动**槽位（`slot-N`），不数 `slot-N.done.*` / `.stale.*` 归档目录
nslots(){ local n=0 i; for i in $(seq 1 8); do [ -f "$DC_SLOT_ROOT/slot-$i/info" ] && n=$((n+1)); done; echo "$n"; }
cleanup_all(){ pkill -9 -f "dc_run.sh (A|B|C)[0-9]*" 2>/dev/null; }
trap cleanup_all EXIT

echo "== 1) 正常长作业不被 steal（SLOTS=1 时第二个 agent 必须等）"
DC_SLOTS=1 bash "$RUN" A1 -- bash -c 'sleep 15' >/dev/null 2>&1 &
A=$!
sleep 2
p=$(ipid slot-1)
if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
  ok "info pid=$p 存活（kill -0 通过）"
else
  bad "info pid='$p' 不可信号（应为主 shell 的 pid）"
fi
# 判据取**语义**（pid 与作业同寿命），不取「等于 $!」：本环境的 `bash file &` 里
# 子进程的 $$ 与父 shell 的 `$!` 差 1（pid 命名空间映射），两者都指 dc_run 本体。
sleep 4
if kill -0 "$p" 2>/dev/null; then ok "作业运行中 info pid 仍存活（t=6s）"; else bad "运行中 info pid 已死（会被误 steal）"; fi
# 第二个 agent：SLOTS=1、超时 3 s ⇒ 应该抢不到（不许 steal）
DC_SLOTS=1 DC_TIMEOUT=3 bash "$RUN" B1 -- bash -c 'sleep 1' >/dev/null 2>&1
rc=$?
if [ "$rc" = 3 ] && ! grep -qE "STEAL" "$LOG"; then
  ok "B1 在 A1 持槽期间未能取到槽（rc=3 超时），且日志无 STEAL"
else
  bad "B1 抢到了槽或日志出现 STEAL（rc=$rc）"
fi
wait $A 2>/dev/null
sleep 1
if grep -qE "A1.*DONE slot=1" "$LOG"; then ok "A1 正常完成并归还槽位"; else bad "A1 未见 DONE"; fi
if kill -0 "$p" 2>/dev/null; then bad "作业结束后 info pid 仍存活（判活不可信）"; else ok "作业结束后 info pid 已退出（与作业同寿命）"; fi

echo "== 2) 属主被 kill -9 后 ≤STALE_MIN 内可回收"
DC_SLOTS=1 bash "$RUN" A2 -- bash -c 'sleep 60' >/dev/null 2>&1 &
A=$!
sleep 2
p=$(ipid slot-1)
kill -9 "$p" 2>/dev/null            # 杀**属主本身**（门禁认的那条 pid；模拟终端被拔掉）
sleep 1
t0=$(date +%s)
DC_SLOTS=1 DC_TIMEOUT=20 DC_DEAD_GRACE=1 bash "$RUN" B2 -- bash -c 'sleep 1' >/dev/null 2>&1
rc=$?
t1=$(date +%s)
if [ "$rc" = 0 ]; then ok "B2 取到槽（耗时 $((t1-t0))s，远小于 STALE_MIN=15min）"; else bad "B2 未能回收槽位（rc=$rc）"; fi
if grep -qE "STEAL slot=1 owner=A2 pid=$p .*dead=1" "$LOG"; then
  ok "日志记录了 STEAL(dead=1)，pid=$p"
else
  bad "日志没有 dead=1 的 STEAL 记录"
fi
pkill -9 -f "sleep 60" 2>/dev/null

echo "== 2b) 心跳新鲜但 pid 不可见（跨 namespace）的活属主：不得被抢占"
# 伪造：pid 是不存在的 4 位数，info 刚 touch（心跳新鲜）⇒ 必须判为**活属主**
: > "$LOG"
mkdir -p "$DC_SLOT_ROOT/slot-1"
printf '%s\n%s\n%s\n' "GhostLive" "999999999" "$(date -Iseconds)" > "$DC_SLOT_ROOT/slot-1/info"
DC_SLOTS=1 DC_TIMEOUT=4 DC_DEAD_GRACE=30 bash "$RUN" B4 -- bash -c 'sleep 1' >/dev/null 2>&1
rc=$?
if [ "$rc" = 3 ] && ! grep -qE "STEAL" "$LOG"; then
  ok "心跳新鲜 ⇒ 不可见 pid 的槽位未被抢占（rc=3 超时，无 STEAL）"
else
  bad "心跳新鲜却被 STEAL（rc=$rc）——跨 namespace 下活属主会被误杀"
fi
mv "$DC_SLOT_ROOT/slot-1" "$DC_SLOT_ROOT/slot-1.ghost" 2>/dev/null

echo "== 3) 并发两 agent 时槽位数不超过 SLOTS"
: > "$LOG"
DC_SLOTS=2 bash "$RUN" A3 -- bash -c 'sleep 12' >/dev/null 2>&1 &
P1=$!
DC_SLOTS=2 bash "$RUN" B3 -- bash -c 'sleep 12' >/dev/null 2>&1 &
P2=$!
sleep 2
n=$(nslots)
[ "$n" = 2 ] && ok "两个 agent 各占一槽（并行槽位=$n）" || bad "并行槽位=$n（应为 2）"
DC_SLOTS=2 DC_TIMEOUT=3 bash "$RUN" C3 -- bash -c 'sleep 1' >/dev/null 2>&1
rc=$?
if [ "$rc" = 3 ] && ! grep -qE "STEAL" "$LOG"; then
  ok "第三个 agent 在 2 槽占满时超时退出、无 STEAL（上限未被突破）"
else
  bad "第三个 agent 越限（rc=$rc）或发生 STEAL"
fi
wait $P1 $P2 2>/dev/null
n=$(nslots)
[ "$n" = 0 ] && ok "全部归还后活动槽位=0" || bad "归还后仍有 $n 个活动槽"

echo "== 4) dc_synth.sh 的内联闸门（同语义：活属主不抢 / 死属主可回收）"
# @spec-why 内联闸门是 dc_run.sh 的第二份实现，此前**没有任何自检**覆盖（它没有心跳，
#   活属主跑过 15 min 就被后来者 steal）。现在它带心跳与 DC_DEAD_GRACE，这里用
#   DC_GATE_ONLY=1（只取槽、持 N 秒、不提交作业）钉住两条判据。
DSYN="$ROOT/utils/dc_synth.sh"
if [ ! -f "$DSYN" ]; then
  bad "missing $DSYN"
else
  rm -f "$T"/dsyn*.log
  : > "$LOG"
  DC_SLOTS=1 DC_SLOT_BEAT_S=1 DC_STALE_SEC=3 DC_GATE_ONLY=1 DC_GATE_HOLD=90 \
    AGENT_TAG=GateT1 bash "$DSYN" > "$T/dsyn-holder.log" 2>&1 &
  H=$!
  # 等 holder 真正拿到槽（它先跑 check_root_clean，取槽有数秒延迟）
  hp=""
  for _i in $(seq 1 60); do hp=$(ipid slot-1); [ -n "$hp" ] && break; sleep 0.5; done
  sleep 1
  if [ -n "$hp" ] && kill -0 "$hp" 2>/dev/null; then
    ok "dc_synth: holder 取得槽位且 info pid 存活（$hp）"
  else
    bad "dc_synth: holder 未取得槽位或 info pid 不可用（$hp）"
  fi
  # 第二个调用者在 holder 存活期间必须**超时退出**（不许 STEAL）。
  # 注意 DC_GATE_TIMEOUT 的粒度是轮询周期（20 s）：3 s 的超时实际在 ~20 s 后触发。
  DC_SLOTS=1 DC_GATE_TIMEOUT=3 DC_GATE_ONLY=1 DC_GATE_HOLD=1 AGENT_TAG=GateT2 \
    bash "$DSYN" > "$T/dsyn-waiter.log" 2>&1
  rc=$?
  if [ "$rc" = 5 ] && ! grep -q STEAL "$T/dsyn-waiter.log"; then
    ok "dc_synth: 活属主槽位未被抢（waiter rc=5 超时）"
  else
    bad "dc_synth: 活属主被抢或退出码异常（rc=$rc, 见 $T/dsyn-waiter.log）"
  fi
  if [ -n "$hp" ] && kill -0 "$hp" 2>/dev/null; then
    ok "dc_synth: 心跳期结束后 info pid 仍存活（$hp）"
  else
    bad "dc_synth: holder 在 waiter 超时期间已退出（$hp）"
  fi
  # 杀掉 holder ⇒ 心跳停 + 属主死 ⇒ 后来者应在 DEAD_GRACE 后可回收
  kill -9 "$hp" 2>/dev/null
  kill -9 "$H" 2>/dev/null
  sleep 2
  DC_SLOTS=1 DC_DEAD_GRACE=1 DC_STALE_SEC=600 DC_GATE_TIMEOUT=10 DC_GATE_ONLY=1 DC_GATE_HOLD=1 \
    AGENT_TAG=GateT3 bash "$DSYN" > "$T/dsyn-reclaim.log" 2>&1
  rc=$?
  if [ "$rc" = 0 ] && grep -q "STEAL slot-1" "$T/dsyn-reclaim.log"; then
    ok "dc_synth: 死属主槽位可回收（STEAL 后取得槽位）"
  else
    bad "dc_synth: 死属主未能回收（rc=$rc, 见 $T/dsyn-reclaim.log）"
  fi
  n=$(nslots)
  [ "$n" = 0 ] && ok "dc_synth: 归还后活动槽位=0" || bad "dc_synth: 归还后仍有 $n 个活动槽"
fi

echo "---- 私有根: $T"
[ "$FAIL" = 0 ] && { echo "RESULT: ALL PASS"; exit 0; }
echo "RESULT: FAIL"; exit 1
