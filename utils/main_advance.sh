#!/usr/bin/env bash
# utils/main_advance.sh <sha> —— 唯一合法的 main 推进入口（2026-11-26 三次丢链事故后固化）
#
# 校验（任一不过即拒绝推进）：
#   1. 当前 main 必须是 <sha> 的祖先（防"整支替换"丢历史）；
#   2. <sha> 相对当前 main 的 diff 非空；
#   3. 打印待推 commit 的 stat，并在推进后复核祖先关系。
#
# 用法：
#   bash utils/main_advance.sh d4aa74cbb          # 推进
#   bash utils/main_advance.sh --check d4aa74cbb  # 只校验，不推进
set -u
SHA=${2:-${1:-}}
CHECK=${CHECK:-0}
case "${1:-}" in --check) CHECK=1;; esac
[ -n "$SHA" ] || { echo "用法: bash utils/main_advance.sh [--check] <sha>" >&2; exit 2; }

git rev-parse --verify "$SHA^{commit}" >/dev/null 2>&1 || { echo "REJECT: $SHA 不是有效 commit" >&2; exit 3; }
OLD=$(git rev-parse main)

if ! git merge-base --is-ancestor "$OLD" "$SHA"; then
  echo "REJECT: 当前 main ($OLD) 不是 $SHA 的祖先 —— 这会丢掉 main 上的历史（三次事故的根因）" >&2
  echo "        正确做法：在含 RTL 链的 worktree 里 git merge <doc-sha>，再推那个 merge sha" >&2
  exit 4
fi

if git diff --quiet "$OLD" "$SHA"; then
  echo "REJECT: $SHA 相对 main 没有内容变化" >&2
  exit 5
fi

echo "=== 待推进 ==="
git log --oneline "$OLD".."$SHA"
echo "=== 顶层 diff ==="
git diff --stat "$OLD" "$SHA" | tail -12

# 类别审计：RTL / 文档 / 工具
RTL=$(git diff --name-only "$OLD" "$SHA" | grep -c '^rtl/' || true)
DOC=$(git diff --name-only "$OLD" "$SHA" | grep -cE '^(docs|spec|plan|reports)/' || true)
UTL=$(git diff --name-only "$OLD" "$SHA" | grep -cE '^(utils|verification|testbenchs)/' || true)
# 自检护栏：commit message 含 "TEST ONLY" 一律拒绝。2026-11-26 事故：我把 CHECK=1 当环境变量
# 传（脚本硬编码 CHECK=0 覆盖），check-only 失效，把自检提交推进了 main。
if git log --format=%s "$OLD".."$SHA" | grep -q "^TEST ONLY"; then
  echo "REJECT: 待推进历史里有 TEST ONLY 提交（自检用提交不得进 main）" >&2
  exit 10
fi

# 状态表核对：goal.tsv 是 keyed 表（criterion → status），改动后必须无重复 key——
# 否则同一 criterion 会有 open/pass 两行并存，只有工具能发现。
if ! git diff --quiet "$OLD" "$SHA" -- plan/ongoing/goal.tsv 2>/dev/null; then
  if uv run --no-project python utils/goal_check.py --verify >/tmp/main_advance_goal.log 2>&1; then
    echo "goal.tsv 改动 → goal_check --verify ✔"
  else
    echo "REJECT: goal.tsv 改动未过 goal_check --verify（重复 key / 状态非法）" >&2
    tail -10 /tmp/main_advance_goal.log >&2
    exit 12
  fi
fi

echo "=== 类别审计 === rtl=$RTL spec/plan/docs=$DOC utils/verification/testbenchs=$UTL"
if [ "${MERGE_FAST:-0}" = 1 ]; then
  # 合并快速门（2026-12-04 用户决策）：fast lint + 典型 sanity 用例，预算 300 s。
  # 取代逐支 VCS（~10 min）与 ACT（~40 min）：合并不再被全量证据串行化。
  echo "=== MERGE_FAST：sanity（lint + 典型用例，≤5 min）==="
  if ! bash "$(dirname "$0")/sanity_merge.sh"; then
    echo "REJECT: sanity 未过（详见 logs/regress 最新报告）" >&2
    exit 8
  fi
  export SKIP_VCS=1
  export SKIP_ACT=1
  export SKIP_ACT_REASON="MERGE_FAST sanity 门（用户 2026-12-04）：lint + 典型用例已跑，全量证据留到批末/里程碑"
fi
if [ "$RTL" -gt 0 ]; then
  echo "=== RTL 改动前置检查 ==="
  # Verilator 只告警、会放过 use-before-declaration；VCS 直接报 Error-[IND]（2026-11-26 实测
  # 官方 local 19/0/0 绿而 VCS 全量例全 BLOCKED）。SC-1-07 的判据是 VCS 编译 rc=0。
  if [ "${SKIP_VCS:-0}" = 1 ]; then
    echo "WARN: SKIP_VCS=1 ⇒ 未跑 VCS 编译（仅允许纯文档/测试用例推进时使用）"
  else
    echo "跑 bash utils/vcs_compile.sh（SC-1-07）…"
    # @spec-why 未显式给 VCS_RROOT 时默认根落在 远端节点 的 $HOME（9.5 TB 池，2026-11-28 已 100% 满），
    #   报错伪装成 "ssh 远端节点 failed" 且每次都挡推进。默认改到 ${EDA_WORKROOT} 可写挂载。
    if [ -z "${VCS_RROOT:-}" ]; then
      export VCS_RROOT=${EDA_WORKROOT:-$HOME/eda/<EDA_USER>}/${EDA_PROJ_DIR:?set EDA_PROJ_DIR}/vcs/advance-$(date +%Y%m%dT%H%M%S)
      echo "VCS_RROOT 未设置 ⇒ 默认 $VCS_RROOT"
    fi
    # 编译目标：**候选树**（main_advance 在待推进的工作树内运行，cwd 即该树）。
    # 历史缺陷（2026-12-03，I-211）：用 $(dirname "$0")/vcs_compile.sh 时 ROOT 解析到主仓，
    #   实际编译的是 main 而不是候选树 ⇒ W2 合并树的 VCS Error-ICSD 被漏判。
    #   vcs_compile 以脚本位置推导 ROOT ⇒ 必须用工作树内的副本（相对路径）。
    if [ -f utils/vcs_compile.sh ]; then VC=utils/vcs_compile.sh; else VC="$(dirname "$0")/vcs_compile.sh"; fi
    bash "$VC" >/tmp/main_advance_vcs.log 2>&1 || true
    # 判据：编译成功 + 零 Error。warncheck 的 rc 会因历史 fatal 码（PCWM-W/SIOB/TBIFASL）恒为 1，
    # 那不是编译失败；这些码单独记台账，不阻塞推进。
    if ! grep -qE 'Error-=0' /tmp/main_advance_vcs.log; then
      echo "REJECT: VCS 编译有 Error（详见 /tmp/main_advance_vcs.log 末尾）" >&2
      tail -20 /tmp/main_advance_vcs.log >&2
      exit 8
    fi
    echo "VCS 编译 Error-=0 ✔（历史 fatal 码不阻塞：PCWM-W/SIOB/TBIFASL）"
  fi
  # ACT 判据（SC-1-04）：按 **rtl_fingerprint** 匹配，不按 sha —— cherry-pick/merge 会改 sha，
  # 但 rtl/** 字节不变时指纹不变，历史证据可直接复用（不必再等 16 min）。
  # 指纹算法与 run_coremark.sh / rtl_fingerprint.sh 同源，summary.json 里带 start/end 两份。
  # 目标树 fp 无条件算一次：SKIP_ACT=1 的绕过路径也要用（官方证据自检、日志可读性），
  # 否则 SKIP_ACT 下官方 fp 比对会拿空串去比、报假的"不一致"。
  ACT_FP=$(bash "$(dirname "$0")/rtl_fingerprint.sh" --rev "$SHA")
  echo "目标树 RTL fp = ${ACT_FP:0:16}"
  if [ "${SKIP_ACT:-0}" = 1 ]; then
    # 绕过必须写明理由（SKIP_ACT_REASON），否则无法区分「合法绕过」与「忘了跑 ACT」
    if [ -z "${SKIP_ACT_REASON:-}" ]; then
      echo "REJECT: SKIP_ACT=1 但未给 SKIP_ACT_REASON —— 绕过 ACT 门必须留理由" >&2
      echo '  例：SKIP_ACT=1 SKIP_ACT_REASON="rtl 指纹与 <rev> 相同(6a7c6aba)，ACT 证据待补" ...' >&2
      exit 11
    fi
    echo "WARN: SKIP_ACT=1 ⇒ 未核对 ACT 证据；理由：$SKIP_ACT_REASON"
  else
    # 证据位置无关：ACT 常在 wt/* 工作树里跑（ACT_RTL_OUT 默认落在当前树）⇒ 一并搜索。
    # 指纹是 rtl/** 字节的摘要，与工作树位置无关，所以跨树匹配是安全的。
    # 2026-11-26：bg_3025 的 summary 落 wt/mmu/logs/... 而门只搜主仓，手工 cp 才被找到——
    # 若长期靠人造搬运，大家只会用 SKIP_ACT 绕过，门就废了。
    # sim_inputs_hash 校验（2026-11-28）：ACT 的判据不只 RTL —— summary 里的 sim_inputs_hash 覆盖
    # rtl/verification/testbenchs/model。只比 rtl_fingerprint 会让"TB 大改（如 536 行探针）"带着旧 ACT 证据过门。
    # 不一致 ⇒ 视为无证据，要求重跑。
    # ACT_FP 取 `--rev $SHA`（目标提交），SIMH 取**当前工作树** ⇒ 树不干净时两者描述不同内容，
    # 会出现"fp 匹配但哈希永不匹配"的诡异拒绝。先断言仿真输入目录干净（2026-11-28，与 fp 那次同源教训）。
    DIRTY=$(git status --porcelain -- rtl verification testbenchs model 2>/dev/null | head -5)
    if [ -n "$DIRTY" ]; then
      echo "REJECT: 仿真输入目录不干净（rtl/verification/testbenchs/model 有改动），指纹/哈希会指向不同内容：" >&2
      echo "$DIRTY" >&2
      echo "  先提交或清理，再推进。" >&2
      exit 13
    fi
    SIMH=$(python3 "$(dirname "$0")/sim_inputs_hash.py" 2>/dev/null | tail -1)
    echo "sim_inputs_hash = ${SIMH:-unknown} (root=$PWD)"
    # @spec-why 搜索根必须含**仓库根下的 wt/***：从 worktree 里执行本脚本时相对 glob `wt/*` 会解析成
    # `<worktree>/wt/*`（不存在）⇒ 明明有 ACT 证据也报"找不到该指纹"（2026-11-28 实测，R4 落地被挡）。
    # linked worktree 里 `--show-toplevel` 返回的是**本 worktree**，不是主仓根 ⇒ 必须用 git-common-dir 的父目录。
    _COMMON=$(git rev-parse --git-common-dir 2>/dev/null || echo "")
    if [ -n "$_COMMON" ]; then _TOP=$(dirname "$(readlink -f "$_COMMON")"); else _TOP=$(pwd); fi
    _ROOTS="logs/act $_TOP/wt/*/logs/act"
    ACT_HIT=$(python3 - "$ACT_FP" "$SIMH" $_ROOTS 2>/dev/null <<'PYEOF' || true
import glob, json, os, sys
fp, want_simh, roots = sys.argv[1], sys.argv[2], sys.argv[3:]
best = None
files = []
for root in roots:
    files += glob.glob(os.path.join(root, "**", "summary.json"), recursive=True)
for f in files:
    try:
        d = json.load(open(f))
    except Exception:
        continue
    # 证据可信条件（严格）：`tree_changed_during_run` 由 `run_rtl.sh` 用**仿真输入内容哈希**
    # （`utils/sim_inputs_hash.py`：rtl/verification/testbenchs/model 的内容）判定，HEAD 漂移只在日志里记一行。
    # 生产者负责精确判真伪，消费者不接受「我来解释为什么这次不算变」——ST10：契约新鲜度是阻断档。
    if d.get("tree_changed_during_run"):
        continue
    start, end = d.get("rtl_fingerprint_start"), d.get("rtl_fingerprint_end")
    if not start or start != end or end != fp:
        continue
    # TB/用例/CoreMark 资产/model 也要对得上：否则"只加 TB 探针"这类改动会复用过期的 ACT 证据。
    sh_start, sh_end = d.get("sim_inputs_hash_start"), d.get("sim_inputs_hash_end")
    if want_simh and (not sh_start or sh_start != sh_end or sh_end != want_simh):
        continue
    # 语料口径（I-206）：判据只认 act-elfs-v3 —— 新 gen 的 act-elfs4k 在 main 等价树上只有 193/246，
    # 拿它当证据等于把门放宽到 193。elf_root 里不含 v3 的一律不算证据。
    if "act-elfs-v3" not in (d.get("elf_root") or ""):
        continue
    ok = (d.get("pass") or 0) >= 228 and d.get("full_corpus") is True and not d.get("unsupported")
    cand = (ok, d.get("generated_at", ""), f, d.get("pass"), d.get("fail"))
    if best is None or cand > best:
        best = cand
if best:
    ok, ts, f, p_, fl = best
    print(("PASS" if ok else "FAIL") + "|%s|%s|%s" % (ts, f, "pass=%s fail=%s" % (p_, fl)))
PYEOF
)
    case "${ACT_HIT%%|*}" in
      PASS)
        echo "ACT 证据 ✔ ${ACT_HIT#PASS|} （指纹 ${ACT_FP:0:8}）—— 门 ≥228"
        ;;
      FAIL)
        echo "REJECT: 该 RTL 指纹的 ACT 只有 ${ACT_HIT#FAIL|}，未过 ≥228（证据不可复用）" >&2
        echo "  复跑：ACT_RTL_OUT=\$PWD/logs/act/rtl/<tag> ACT_RTL_JOBS=24 ACT_RTL_ELF_ROOT=${OPENPIF_HOME:-$(cd "$(dirname "$0")/.." && pwd)}/logs/act/work/act-elfs-v3 bash verification/testcases/riscv/act4/run_rtl.sh" >&2
        exit 9
        ;;
      *)
        echo "REJECT: 找不到该 RTL 指纹（${ACT_FP:0:8}）的 ACT 证据 —— 含 RTL 改动必须先跑 ACT ≥228" >&2
        echo "  复跑：ACT_RTL_OUT=\$PWD/logs/act/rtl/<tag> ACT_RTL_JOBS=24 ACT_RTL_ELF_ROOT=${OPENPIF_HOME:-$(cd "$(dirname "$0")/.." && pwd)}/logs/act/work/act-elfs-v3 bash verification/testcases/riscv/act4/run_rtl.sh" >&2
        exit 9
        ;;
    esac
  fi
  # 参考 TB 全量例：**参考基线，非判据**（2026-12-08 ，台账 I-OFFICIAL19-GATE-OFF）。
  #   等价的域覆盖由 ACT ≥228 + directed（verification/testcases/directed/run_all.sh）
  #   + legacy 承担；这里只把"最近的官方 summary 属于哪棵树"打出来供人对照。
  OFF_SUM=$(ls -t logs/vendor_tb/latest/summary.md wt/*/logs/vendor_tb/latest/summary.md 2>/dev/null | head -1)
  if [ -n "$OFF_SUM" ]; then
    OFF_FP=$(grep -oE 'RTL fp: `[0-9a-f]+`' "$OFF_SUM" 2>/dev/null | head -1 | tr -d '`' | awk '{print $3}')
    if [ -z "$OFF_FP" ]; then
      echo "INFO: 官方参考基线无 fp 行（老 summary）：$OFF_SUM（不参与判据）"
    elif [ "${ACT_FP}" != "$OFF_FP" ]; then
      echo "INFO: 官方参考基线的 RTL fp (${OFF_FP:0:8}) ≠ 目标树 (${ACT_FP:0:8})：$OFF_SUM（不参与判据）"
    else
      echo "INFO: 官方参考基线 ✔ $OFF_SUM（指纹 ${OFF_FP:0:8} 与目标树一致；不参与判据）"
    fi
  fi
  echo "另需：lint(12) + directed（verification/testcases/directed/run_all.sh）+ 全量 legacy"
fi

if [ "$CHECK" = 1 ]; then echo "[check-only] 通过，未推进"; exit 0; fi

# 防丢提交（2026-12-04 事故 ×2）：长门禁期间 main 可能被其它提交推进；
# 此时 branch -f 会把它静默回退。必须断言 main 仍停在本次推进的基线 OLD 上。
if [ "$(git rev-parse main)" != "$OLD" ]; then
  echo "REJECT: main 在门禁期间前移（$(git rev-parse --short main) != $OLD）——重跑推进" >&2
  exit 4
fi
git branch -f main "$SHA" || exit 6
NEW=$(git rev-parse main)
echo "=== 推进后复核 ==="
git log --oneline -3 main
if ! git merge-base --is-ancestor "$OLD" "$NEW"; then
  echo "FAIL: 推进后 $OLD 不再是 main 的祖先（不应发生）" >&2; exit 7
fi
echo "OK: main $OLD -> $NEW"
