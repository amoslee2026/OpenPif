#!/usr/bin/env python3
"""wbs_converge.py —— Goal-driven Graph WBS 自动收敛驱动（唯一入口，无人值守）。

五个子命令对应 `docs/wbs-flow-graph/06-omp-checks.md §11.6` 的五步轮，
**退出码即控制流**（全子命令共用一张表）：

    0 = 继续 | 2 = 环境/解析错误 | 3 = signoff 就绪 | 4 = 升级停派 | 5 = 空转轮
    （`record` 另有 6 = 同 (task_id,attempt) 重复，幂等丢弃）

用法：
    uv run --no-project python utils/wbs_converge.py status  [--json|--brief] [--apply] [--timeout N]
    uv run --no-project python utils/wbs_converge.py plan    [--json] [--dry-run] [--cap N]
    uv run --no-project python utils/wbs_converge.py record  --id ID --attempt N --state S [--evidence P] [--gate G] [--agent A]
    uv run --no-project python utils/wbs_converge.py round   [--json] [--dry-run] [--no-export]
    uv run --no-project python utils/wbs_converge.py signoff [--rev TAG]
    公共开关：`--state-dir DIR`（以上全部写到 DIR，含 `DIR/graph/`；且绝不写
    `goal.tsv` / `task_changelog.tsv` / `dispatch_queue.tsv`，用于自测零污染）

设计约束（不要绕过）：
- 判据执行只有一处实现 = `utils/goal_board.py` 的 `rows()` / `run()`（本文件 import 复用）；
- 图 ready 子集只有一处实现 = 子进程调 `utils/wbs_ready.py --json`（禁止在此重算一遍）；
- `dispatch_spec.tsv` 解析、域相交判定、主树 `rtl/` 脏检查都在本文件（`goal_dispatch.py` 薄委派调本文件）。

写盘口径：
- 默认状态根 = `plan/ongoing/converge/`，图派生 = `plan/ongoing/graph/`；
- `status --json` / `--brief` 是**只读展示模式**（不写任何文件），便于巡检与机器消费；
- `--dry-run`（plan/round）只打印，不写盘；
- `--apply` 只改 `goal.tsv` 的 `status` / `last_check` 两列（其余列与 TAB 数保持原样）。
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import pathlib
import re
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))

import goal_board  # noqa: E402  —— 唯一判据执行实现（rows/run）

ON = ROOT / "plan" / "ongoing"
# 路径适配（2026-11-29）：payload sync（a5eebde5d）后台账唯一正确路径是 `plan/goal.tsv`
# （`utils/goal_check.py` 的 `_guard_wrong_path()` 明确禁止 `plan/ongoing/goal.tsv`）；
# 老路径仅作旧检出的兜底。
_GOAL_CANDIDATES = (ROOT / "plan" / "goal.tsv", ON / "goal.tsv")
GOAL = next((p for p in _GOAL_CANDIDATES if p.is_file()), _GOAL_CANDIDATES[0])
SPEC = ON / "dispatch_spec.tsv"
TASK_STATUS = ON / "task_status.tsv"
OWNERSHIP = ON / "file_ownership.md"
变更记录 = ON / "task_changelog.tsv"
QUEUE = ON / "dispatch_queue.tsv"
WBS = ON / "wbs.md"
GRAPH = ON / "graph"
PROPOSALS = ROOT / "plan" / "proposals"

DEFAULT_STATE = ON / "converge"
DEFAULT_TIMEOUT = 120
DEFAULT_CAP = 6

# 封闭词表（§11.6）
VERDICTS = ("GREEN", "RED", "STALE", "BLOCKED", "WAIVED")
GAPS = ("none", "code", "evidence", "spec", "blocked")

# 视为「成功回包」的 state（§11.2 回包四字段）
DONE_STATES = ("done", "ready", "pass")
# changelog 的结构操作（§14.4 struct_ops）
STRUCT_OPS = ("add", "split", "merge", "drop")

TSV_STATUS = ["id", "ledger_status", "probe", "verdict", "gap_class", "note",
              "evidence", "evidence_rev"]
TSV_DISPATCH = ["ts", "round", "task_id", "attempt", "sc", "agent", "fp", "state",
                "gate", "evidence"]
TSV_ESC = ["ts", "kind", "target", "reason", "evidence"]
TSV_REPLAN = ["ts", "op", "target", "reason"]
TSV_ROUNDS = ["round", "flips", "blocked", "struct_ops", "carry_over", "phi",
              "proposals_in", "proposals_applied"]
TSV_FLIPS = ["round", "criterion", "dir"]
TSV_STATUS_PREV = ["id", "status"]

# 判据行缓存（惰性填充：只在需要 producer_cmd 时读一次 goal.tsv）
_GOALS: dict[str, dict] = {}


# ---------------------------------------------------------------- 通用小工具
def _now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _ensure(p: pathlib.Path) -> pathlib.Path:
    p.parent.mkdir(parents=True, exist_ok=True)
    return p


def _write(p: pathlib.Path, text: str) -> None:
    _ensure(p).write_text(text, encoding="utf-8")


def _append(p: pathlib.Path, line: str) -> None:
    _ensure(p)
    with p.open("a", encoding="utf-8") as fh:
        fh.write(line.rstrip("\n") + "\n")


def _read_tsv(p: pathlib.Path) -> list[dict]:
    """读带表头的 TSV（跳过空行与 `#` 注释）；无文件/无数据返回 []。"""
    if not p.is_file():
        return []
    lines = [ln for ln in p.read_text(errors="ignore").splitlines()
             if ln.strip() and not ln.startswith("#")]
    if len(lines) < 2:
        return []
    hdr = lines[0].split("\t")
    out = []
    for ln in lines[1:]:
        f = ln.split("\t")
        if len(f) < len(hdr):
            f += [""] * (len(hdr) - len(f))
        out.append(dict(zip(hdr, f)))
    return out


def _split_domains(raw: str) -> list[str]:
    return [d.strip().rstrip("/") for d in re.split(r"[,;]", raw or "")
            if d.strip() and d.strip() not in ("-", "—")]


def state_dir(arg: str | None) -> pathlib.Path:
    """`--state-dir` ⇒ 全部产物根；未给 ⇒ `plan/ongoing/converge`。"""
    return pathlib.Path(arg).resolve() if arg else DEFAULT_STATE


def graph_dir(arg: str | None) -> pathlib.Path:
    """轮次三表所在目录：显式 `--state-dir` 时落 `DIR/graph/`，否则 `plan/ongoing/graph/`。"""
    return (pathlib.Path(arg).resolve() / "graph") if arg else GRAPH


def _fp() -> str:
    """当前工作树 rtl 指纹 = `bash utils/rtl_fp.sh` 末行。"""
    try:
        r = subprocess.run(["bash", "utils/rtl_fp.sh"], cwd=ROOT,
                           capture_output=True, text=True, timeout=300)
    except (OSError, subprocess.TimeoutExpired):
        return "unknown"
    lines = [ln.strip() for ln in r.stdout.splitlines() if ln.strip()]
    return lines[-1] if lines else "unknown"


def _is_hex_rev(rev: str) -> bool:
    """`evidence_rev` 是否为「指纹式 rev」（8+ hex）；tag 式 rev 不参与 STALE 判定。"""
    return bool(re.fullmatch(r"[0-9a-fA-F]{8,64}", (rev or "").strip()))


# ---------------------------------------------------------------- 台账读取
def spec_rows() -> dict[str, dict]:
    """`dispatch_spec.tsv` → {sc: row}（唯一实现，goal_dispatch 复用）。"""
    out: dict[str, dict] = {}
    if not SPEC.is_file():
        return out
    hdr = None
    for ln in SPEC.read_text(errors="ignore").splitlines():
        if not ln or ln.startswith("#"):
            continue
        f = ln.split("\t")
        if hdr is None:
            hdr = f
            continue
        if len(f) == len(hdr):
            out[f[0]] = dict(zip(hdr, f))
    return out


def dispatch_stats(sd: pathlib.Path) -> dict[str, tuple[int, bool]]:
    """从 `dispatches.tsv` 汇总 {key: (最大 attempt, 是否已 done)}；key = sc 或 task_id。"""
    stats: dict[str, tuple[int, bool]] = {}
    for r in _read_tsv(sd / "dispatches.tsv"):
        try:
            att = int(r.get("attempt") or 0)
        except ValueError:
            continue
        done = (r.get("state", "").strip().lower() in DONE_STATES)
        for key in (r.get("sc", "").strip(), r.get("task_id", "").strip()):
            if not key or key == "-":
                continue
            old = stats.get(key, (0, False))
            stats[key] = (max(old[0], att), old[1] or done)
    return stats


def inflight_domains() -> list[tuple[str, list[str]]]:
    """在飞占用域 = `task_status.tsv` 的 in_progress 行 + `file_ownership.md` 仍在其列的行。

    只有「owner 仍出现在 in_progress」的所有权行才算占用（历史波次的行不算）。
    """
    out: list[tuple[str, list[str]]] = []
    active: set[str] = set()
    for r in _read_tsv(TASK_STATUS):
        if r.get("state", "").strip() != "in_progress":
            continue
        active.add(r.get("owner", "").strip())
        doms = _split_domains(r.get("gate_evidence", ""))
        if doms:
            out.append((r.get("task_id", "?"), doms))
    if not OWNERSHIP.is_file():
        return out
    for ln in OWNERSHIP.read_text(errors="ignore").splitlines():
        if not ln.startswith("|") or "---" in ln:
            continue
        cells = [c.strip() for c in ln.strip().strip("|").split("|")]
        if len(cells) < 3:
            continue
        paths = re.findall(r"`([^`]+)`", cells[0])
        owner = cells[1].strip("` ")
        if not paths or not owner or "free" in owner.lower() or owner not in active:
            continue
        doms = [p.rstrip("/") for p in paths if "/" in p or p.endswith(".sv")]
        if doms:
            out.append((f"own:{owner}", doms))
    return out


def overlap(a: list[str], b: list[str]) -> list[str]:
    """组件级前缀相交（与 `wbs_ready.conflict` 同口径）。"""
    hits = []
    for x in a:
        for y in b:
            x, y = x.strip().rstrip("/"), y.strip().rstrip("/")
            if x and y and (x == y or x.startswith(y + "/") or y.startswith(x + "/")):
                hits.append(f"{x}∩{y}")
    return hits


def rtl_dirty() -> tuple[bool, str]:
    """主检出 `rtl/` 是否脏（在飞改动应留在 worktree，主树应干净）；返回 (是否脏, 摘要)。"""
    try:
        p = subprocess.run(["git", "status", "--porcelain", "rtl/"], cwd=ROOT,
                           capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired):
        return True, "git status 失败"
    dirty = [ln for ln in p.stdout.splitlines() if ln.strip()]
    return bool(dirty), ("; ".join(dirty[:4]) if dirty else "")


def carry_over() -> int:
    """WBS 表 carry-over 条数：`wbs.md` 带 `carry-over` 表头的数据行中末列非空者。"""
    if not WBS.is_file():
        return 0
    n, active = 0, False
    for ln in WBS.read_text(errors="ignore").splitlines():
        if not ln.startswith("|"):
            active = False
            continue
        cells = [c.strip() for c in ln.strip().strip("|").split("|")]
        if any(c.lower() == "carry-over" for c in cells):
            active = True
            continue
        if not active or "---" in ln:
            continue
        last = cells[-1] if cells else ""
        if last not in ("", "-", "—", "–"):
            n += 1
    return n


# ---------------------------------------------------------------- ① status
def compute_status(timeout: int = DEFAULT_TIMEOUT,
                   sd: pathlib.Path | None = None) -> list[dict]:
    """逐条实测判据 → status 行（不写盘）。

    契约：跳过 `G-` 行；`waived`/`abandoned` ⇒ WAIVED 不跑；`blocked` ⇒ BLOCKED 不跑；
    其余跑 `check_cmd`（`/bin/bash -c`、cwd=仓根、默认 120s），rc=0 ⇒ GREEN；
    STALE = 实测绿但 `evidence_rev` 是 8+ hex 且 ≠ 当前 rtl_fp。
    """
    sd = sd or DEFAULT_STATE
    src = goal_board.rows()
    if not src:
        return []
    spec = spec_rows()
    stats = dispatch_stats(sd)
    fp: str | None = None
    out: list[dict] = []
    for r in src:
        sid = r.get("id", "").strip()
        if not sid or sid.startswith("G-"):
            continue
        ledger = r.get("status", "-").strip() or "-"
        rev = r.get("evidence_rev", "-").strip() or "-"
        evidence = r.get("evidence", "-").strip() or "-"
        if ledger in ("waived", "abandoned"):
            verdict, probe = "WAIVED", "-"
            note = r.get("waiver", "").strip()[:140] or ledger
        elif ledger == "blocked":
            verdict, probe = "BLOCKED", "-"
            note = r.get("waiver", "").strip()[:140] or "台账 blocked"
        else:
            ok, probe = goal_board.run(r, timeout)
            verdict = "GREEN" if ok else "RED"
            note = probe
            if ok and _is_hex_rev(rev):
                if fp is None:
                    fp = _fp()
                if fp not in ("", "unknown") and rev != fp:
                    verdict = "STALE"
                    note = f"证据 rev={rev} ≠ 当前 rtl_fp={fp}"
        # gap_class 封闭分类
        if verdict == "WAIVED":
            gap = "none"
        elif verdict == "BLOCKED":
            gap = "blocked"
        elif verdict == "GREEN":
            gap = "none"
        elif verdict == "STALE":
            gap = "evidence"
        else:
            gap = "code" if sid in spec else "spec"
        att, done = stats.get(sid, (0, False))
        if gap in ("code", "evidence", "spec") and att >= 2 and not done:
            gap = "blocked"          # 同 SC attempt≥2 未 done ⇒ 结构性阻塞
            note = f"{note}；attempt={att} 未 done ⇒ 转 blocked"
        out.append({
            "id": sid, "ledger_status": ledger, "probe": probe, "verdict": verdict,
            "gap_class": gap, "note": note[:140], "evidence": evidence,
            "evidence_rev": rev,
        })
    return out


def write_status(sd: pathlib.Path, rows: list[dict]) -> None:
    head = "\t".join(TSV_STATUS)
    body = "\n".join("\t".join(str(r.get(c, "")) for c in TSV_STATUS) for r in rows)
    _write(sd / "status.tsv", head + "\n" + body + "\n")
    stamp = _now()
    grep = sum(1 for r in rows if r["verdict"] in ("GREEN", "WAIVED"))
    lines = [f"# Goal 收敛实测（{stamp}）", "",
             f"- 来源：`plan/ongoing/goal.tsv`；探针：`utils/goal_board.py`",
             f"- 绿 {grep} / 共 {len(rows)}；缺口 {sum(1 for r in rows if r['gap_class'] != 'none')}",
             "", "| SC | 台账 | 实测 | 缺口类别 | 备注 |", "|---|---|---|---|---|"]
    for r in rows:
        lines.append(f"| {r['id']} | {r['ledger_status']} | {r['verdict']} | "
                     f"{r['gap_class']} | {r['note']} |")
    _write(sd / "status.md", "\n".join(lines) + "\n")


def read_status(sd: pathlib.Path) -> list[dict]:
    return _read_tsv(sd / "status.tsv")


def _ready(rows: list[dict], carry: int) -> bool:
    return bool(rows) and carry == 0 and all(
        r.get("verdict") in ("GREEN", "WAIVED") for r in rows)


def apply_status(rows: list[dict]) -> list[tuple[str, str, str, str]]:
    """`--apply`：只改 goal.tsv 的 status/last_check 两列；GREEN⇒pass、RED/STALE⇒open。"""
    by_id = {r["id"]: r for r in rows}
    lines = GOAL.read_text(errors="ignore").splitlines()
    hdr = None
    # 列定位按表头名（2026-11-29 适配：goal.tsv 增 `milestone` 列后各列整体右移一位，
    # 仍按 §4.1 的序号 7/8 写会改到 `evidence_rev`/`status` ⇒ 损坏台账）
    i_status, i_check = 7, 8
    changes: list[tuple[str, str, str, str]] = []
    out: list[str] = []
    stamp = _now()
    for ln in lines:
        if not ln or ln.startswith("#"):
            out.append(ln)
            continue
        f = ln.split("\t")
        if hdr is None:
            hdr = f
            i_status = hdr.index("status") if "status" in hdr else i_status
            i_check = hdr.index("last_check") if "last_check" in hdr else i_check
            out.append(ln)
            continue
        if len(f) < len(hdr) or f[0] not in by_id:
            out.append(ln)
            continue
        r = by_id[f[0]]
        if r["verdict"] in ("WAIVED", "BLOCKED"):
            out.append(ln)
            continue
        tgt = "pass" if r["verdict"] == "GREEN" else "open"
        cur = f[i_status]
        if cur != tgt:
            f[i_status] = tgt
            changes.append((f[0], cur, tgt, r["verdict"]))
        f[i_check] = stamp
        out.append("\t".join(f))
    _write(GOAL, "\n".join(out) + "\n")
    if changes:
        detail = "; ".join(f"{s} {a}->{b}({v})" for s, a, b, v in changes)
        _append(变更记录, "\t".join([
            "goal.tsv", stamp, "check", "applied", detail,
            "wbs_converge.py", "plan/ongoing/converge/status.tsv"]))
    return changes


def cmd_status(a) -> int:
    sd, gd = state_dir(a.state_dir), graph_dir(a.state_dir)
    rows = compute_status(a.timeout, sd)
    if not rows:
        print(f"[status] 读不到 {GOAL}（或台账列数不符）", file=sys.stderr)
        return 2
    if a.apply:
        if a.state_dir:
            print("[status] --state-dir 下禁止 --apply（不得写 goal.tsv）", file=sys.stderr)
            return 2
        changes = apply_status(rows)
        for sid, old, new, v in changes:
            print(f"[apply] {sid}: {old} -> {new}（实测 {v}）")
    carry = carry_over()
    ready = _ready(rows, carry)
    if not (a.json or a.brief):
        write_status(sd, rows)
    if a.json:
        print(json.dumps({
            "fp": _fp(),
            "carry_over": carry, "ready": ready, "rows": rows,
            "summary": {
                "green": sum(1 for r in rows if r["verdict"] == "GREEN"),
                "gaps": sum(1 for r in rows if r["gap_class"] != "none"),
                "by_gap": {g: sum(1 for r in rows if r["gap_class"] == g) for g in GAPS},
            },
        }, ensure_ascii=False, indent=1))
    elif a.brief:
        for r in rows:
            print(f"{r['id']}\t{r['verdict']}\t{r['gap_class']}\t{r['note'][:80]}")
    else:
        w = max(len(r["id"]) for r in rows) + 1
        print(f"{'SC':<{w}} {'台账':<9} {'实测':<8} {'缺口':<9} 备注")
        print("-" * 110)
        for r in rows:
            print(f"{r['id']:<{w}} {r['ledger_status']:<9} {r['verdict']:<8} "
                  f"{r['gap_class']:<9} {r['note']}")
        print(f"\n[status] 已写 {sd / 'status.tsv'}（+status.md）；carry_over={carry}"
              f"{'；SIGNOFF-READY' if ready else ''}")
    return 3 if ready else 0


# ---------------------------------------------------------------- ② plan
def _waves(sd: pathlib.Path) -> dict | None:
    p = sd / "wave.json"
    if not p.is_file():
        return None
    try:
        return json.loads(p.read_text(errors="ignore"))
    except (OSError, json.JSONDecodeError):
        return None


def last_round(gd: pathlib.Path) -> int:
    rounds = _read_tsv(gd / "rounds.tsv")
    nums = []
    for r in rounds:
        try:
            nums.append(int(r.get("round") or 0))
        except ValueError:
            continue
    return max(nums) if nums else 0


def oscillating(gd: pathlib.Path, extra: list[dict] | None = None) -> dict[str, int]:
    """最近 5 轮同 SC `dir=red` 计数（§13.4 检查 8 口径）。"""
    rows = _read_tsv(gd / "flips.tsv")
    if extra:
        rows = rows + extra
    nums = []
    for r in rows:
        try:
            nums.append(int(r.get("round") or 0))
        except ValueError:
            continue
    if not nums:
        return {}
    top = max(nums)
    cnt: dict[str, int] = {}
    for r in rows:
        try:
            rn = int(r.get("round") or 0)
        except ValueError:
            continue
        if rn > top - 5 and r.get("dir") == "red":
            sc = r.get("criterion", "")
            cnt[sc] = cnt.get(sc, 0) + 1
    return {k: v for k, v in cnt.items() if v >= 3}


def _ready_batch(cap: int) -> tuple[list[dict], list[dict], str]:
    """子进程调 `wbs_ready.py --json --cap`（唯一实现，不在此重算）。"""
    try:
        p = subprocess.run([sys.executable, "utils/wbs_ready.py", "--json",
                            "--cap", str(max(1, cap))],
                           cwd=ROOT, capture_output=True, text=True, timeout=300)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return [], [{"id": "wbs_ready", "why": f"调用失败：{exc}"}], str(exc)
    if p.returncode != 0:
        note = (p.stdout + p.stderr).strip().splitlines()
        return [], [{"id": "wbs_ready", "why": f"rc={p.returncode} {note[-1] if note else ''}"[:160]}], ""
    try:
        data = json.loads(p.stdout)
    except json.JSONDecodeError as exc:
        return [], [{"id": "wbs_ready", "why": f"JSON 不可解析：{exc}"}], ""
    return data.get("batch", []), data.get("skipped", []), ""


def _prompt(it: dict, extra: str = "") -> str:
    dom = ", ".join(it["domains"]) or "（见验收原文；无独立域）"
    lines = [
        f"# {it['id']} · {it['sc']} · kind={it['kind']} · attempt={it['attempt']}",
        "",
        "## 目标",
        f"消除判据 `{it['sc']}` 的缺口（{it.get('why', '实测红')}），本片只做该缺口。",
        "",
        "## 文件域（互斥）",
        dom,
        "- 在飞期间不得编辑域外文件；需跨界时先回报，不自行扩域。",
        "",
        "## 验收（可机检，命令原文）",
        it["acceptance"],
        f"- 机检入口：`{it['gate']}`（退出码 0 = 过）",
        "",
        "## 停手规则",
        it["stop_rule"],
        "",
        "## worktree",
        f"- 路径：`{ROOT}/wt/autopilot-{it['id']}`（隔离树，不改主 checkout）",
        "",
        "## 禁改清单",
        "- 不改 `plan/ongoing/goal.tsv` 的判据与 `statement`（放宽判据不是你的权限）；",
        "- 不改台账本体 `plan/ongoing/{goal.tsv,task_status.tsv,task_changelog.tsv,dispatch_*}` 与派生视图 `plan/ongoing/graph/**`；域内 Plan 文档可改；",
        "- 不改域外 RTL/TB；不改本片验收命令；禁止 `|| true` / 标 `skip`。",
    ]
    if extra:
        lines += ["", extra]
    lines += [
        "",
        "## 回包（末行四字段，TAB 分隔，其余行不要出现机器可读字段）",
        f"`{it['id']}#{it['attempt']}\t<state>\t<evidence-path>\t<gate 结论>`",
        "- state ∈ {ready, failed, blocked}；evidence-path 为仓内相对路径。",
    ]
    return "\n".join(lines)


def _schema(it: dict) -> dict:
    return {
        "k_id": it["id"], "attempt": it["attempt"],
        "fields": ["k_id", "attempt", "state", "evidence", "gate"],
        "states": ["ready", "failed", "blocked"],
        "last_line": f"{it['id']}#{it['attempt']}\t<state>\t<evidence-path>\t<gate 结论>",
        "schemaMode": "strict",
    }


def plan_batch(rows: list[dict], cap: int = DEFAULT_CAP, sd: pathlib.Path | None = None,
               gd: pathlib.Path | None = None, write: bool = False) -> dict:
    """把 status 行 + 图 ready 子集变成可派切片（过 g1–g5，只记账不中断）。"""
    sd = sd or DEFAULT_STATE
    gd = gd or GRAPH
    spec = spec_rows()
    fp = _fp()
    stats = dispatch_stats(sd)
    # g1：同「目标+指纹」已派过才拦。已完成/已交付的 state 不再重派；
    # 失败/未解析的 attempt 允许在同指纹上重试一次（attempt 预算由 g2 管，§11.4）。
    tried = {(r.get("sc", ""), r.get("fp", "")) for r in _read_tsv(sd / "dispatches.tsv")
             if r.get("state", "").strip().lower() in DONE_STATES}
    tried_ids = {(r.get("task_id", ""), r.get("fp", "")) for r in _read_tsv(sd / "dispatches.tsv")
                 if r.get("state", "").strip().lower() in DONE_STATES}
    osc = oscillating(gd)
    inflight = inflight_domains()
    dirty, dirty_note = rtl_dirty()

    batch: list[dict] = []
    skipped: list[dict] = []
    escalations: list[dict] = []
    queue_rows: list[list[str]] = []

    def _accept_domains(dom: list[str]) -> str:
        for b in batch:
            hit = overlap(dom, b["domains"])
            if hit:
                return f"同批域冲突：{b['id']} {'/'.join(hit)}"
        return ""

    # ---- 候选 A：实测缺口（gap_class ∈ {code,evidence,spec}）
    for r in rows:
        sc, gap = r["id"], r["gap_class"]
        if gap not in ("code", "evidence", "spec"):
            continue
        spec_row = spec.get(sc, {})
        att = stats.get(sc, (0, False))[0] + 1
        if gap == "spec" or (gap == "code" and not spec_row):
            kind, prefix = "plan", "P-AUTO"
        elif gap == "evidence":
            kind, prefix = "evidence", "K-AUTO"
        else:
            kind, prefix = "task", "K-AUTO"
        item_id = f"{prefix}-{sc}-{att}"
        doms = (["plan/proposals"] if kind == "plan"
                else _split_domains(spec_row.get("file_domains", "")))
        why: list[str] = []
        producer = "-"
        if kind == "evidence":
            if not _GOALS:
                _GOALS.update({x.get("id", ""): x for x in goal_board.rows()})
            producer = (_GOALS.get(sc) or {}).get("producer_cmd", "-").strip() or "-"
            if producer == "-":
                why.append("kind=evidence 但 `producer_cmd` 为 `-`（静态断言）"
                           "⇒ 无证据可重跑，只能走 proposal")
        att_seen, done = stats.get(sc, (0, False))
        if (sc, fp) in tried:
            why.append(f"g1 同 sc+fp 已派过：{sc}@{fp}")
        if att_seen >= 2 and not done:
            why.append(f"g2 attempt={att_seen} 未 done ⇒ 停派，转结构改造")
            escalations.append({"kind": "attempts-exhausted", "target": sc,
                                "reason": f"attempt={att_seen} 仍未 done，"
                                          f"gap_class={gap}", "evidence": f"{sd}/dispatches.tsv"})
        if osc.get(sc):
            why.append(f"g5 振荡：最近 5 轮 dir=red 计数={osc[sc]}")
            escalations.append({"kind": "oscillation", "target": sc,
                                "reason": f"最近 5 轮 dir=red {osc[sc]} 次，必须 split/rewire",
                                "evidence": f"{gd}/flips.tsv"})
        if kind != "plan":
            for tid, idoms in inflight:
                hit = overlap(doms, idoms)
                if hit:
                    why.append(f"g3 域冲突：{tid} 占用 {'、'.join(hit)}")
        if kind != "evidence" and dirty:
            why.append(f"g4 主树 rtl/ 不干净：{dirty_note}")
        if not why:
            conflict = _accept_domains(doms)
            if conflict:
                why.append(conflict)
        if why:
            skipped.append({"id": item_id, "why": "；".join(why)})
            queue_rows.append([sc, "BLOCKED", spec_row.get("workline", "-"),
                               spec_row.get("file_domains", "-"),
                               spec_row.get("acceptance", "-"), "；".join(why)])
            continue

        if kind == "plan":
            acceptance = ("`plan/proposals/<id>.tsv` 7 列表头齐备且 "
                          "`utils/wbs_proposal_check.py --dir plan/proposals` rc=0")
            gate = "uv run --no-project python utils/wbs_proposal_check.py --dir plan/proposals"
            stop_rule = "提案被 adjudicate 拒绝即停手回报，不改判据本身"
            extra = ("## 只许写\n- 只能写 `plan/proposals/P-AUTO-*.tsv`（7 列，§14.6）；"
                     "不得动台账/图/RTL。")
        elif kind == "evidence":
            acceptance = (f"重跑 producer_cmd 后 `{sc}` 的 check_cmd 返回 0，"
                          f"且 evidence_rev == 当前 rtl_fp")
            gate = producer
            stop_rule = spec_row.get("stop_rule", "重跑两轮仍 STALE ⇒ 停手回报")
            extra = (f"## 证据重跑（producer_cmd 原文）\n```bash\n{producer}\n```\n"
                     "- 证据路径必须含 UTC stamp，不得覆盖旧证据。")
        else:
            acceptance = spec_row.get("acceptance", "见 goal.tsv 判据原文")
            gate = f"uv run --no-project python utils/goal_check.py --run --only {sc}"
            stop_rule = spec_row.get("stop_rule", "同一子步 2 次不达标 ⇒ 停手回报")

        it = {
            "id": item_id, "sc": sc, "kind": kind,
            "owner": "Planner" if kind == "plan" else f"Auto-{sc}",
            "attempt": att, "domains": doms, "acceptance": acceptance,
            "gate": gate, "stop_rule": stop_rule,
        }
        it["prompt"] = _prompt(it, extra if kind != "task" else "")
        it["output_schema"] = _schema(it)
        it["why"] = f"{r['verdict']}/{gap}: {r['note'][:100]}"
        batch.append(it)
        queue_rows.append([sc, "READY", spec_row.get("workline", "-"),
                           spec_row.get("file_domains", "-"),
                           spec_row.get("acceptance", "-"), "-"])

    # ---- 候选 B：图 ready 子集（唯一实现 = wbs_ready.py）
    remaining = max(0, cap - len(batch))
    if remaining:
        wb, wskip, _ = _ready_batch(remaining)
        skipped += wskip
        for t in wb:
            doms = [d for d in t.get("domains", []) if d]
            item_id = t["id"]
            att = stats.get(item_id, (0, False))[0] + 1
            owner = str(t.get("owner", "-")).strip()
            # 只有带独占文件域的执行体切片才可自动派发：main/TBD 是编排与收口动作，
            # 无域切片（"-"）无法做范围闸（§12.1 #4），自动派出去就会绕过合并窗口。
            if not doms or owner in ("", "-", "main", "Main", "TBD"):
                skipped.append({"id": item_id,
                                "why": "g6 图切片无独占文件域或 owner 非执行体（§12.1 #4）"})
                continue
            why = []
            if (item_id, fp) in tried_ids:
                why.append(f"g1 同 task+fp 已派过：{item_id}@{fp}")
            for tid, idoms in inflight:
                hit = overlap(doms, idoms)
                if hit:
                    why.append(f"g3 域冲突：{tid} 占用 {'、'.join(hit)}")
            if dirty:
                why.append(f"g4 主树 rtl/ 不干净：{dirty_note}")
            if not why:
                conflict = _accept_domains(doms)
                if conflict:
                    why.append(conflict)
            if why:
                skipped.append({"id": item_id, "why": "；".join(why)})
                continue
            it = {
                "id": item_id, "sc": "-", "kind": "task", "owner": t.get("owner", "-"),
                "attempt": att, "domains": doms,
                "acceptance": t.get("gate", "-"), "gate": t.get("gate", "-"),
                "stop_rule": "同一子步 2 次不达标 ⇒ 停手回报",
            }
            it["prompt"] = _prompt(it)
            it["output_schema"] = _schema(it)
            it["why"] = f"graph-ready: {t.get('title', '')[:80]}"
            batch.append(it)

    result = {"round": last_round(gd) + 1, "fp": fp, "batch": batch,
              "skipped": skipped, "escalations": escalations,
              "queue_rows": queue_rows, "rtl_dirty": (not dirty)}

    if write:
        _write(sd / "wave.json", json.dumps(
            {"round": result["round"], "fp": fp, "batch": batch, "skipped": skipped},
            ensure_ascii=False, indent=1) + "\n")
        # 队列：默认落 plan/ongoing/dispatch_queue.tsv；显式 --state-dir 时落 DIR/ 下
        qpath = (ON / "dispatch_queue.tsv") if sd == DEFAULT_STATE else (sd / "dispatch_queue.tsv")
        head = "sc\tverdict\tworkline\tfile_domains\tacceptance\treasons"
        _write(qpath, head + "\n" +
               "\n".join("\t".join(r) for r in queue_rows) + "\n")
        _write_escalations(sd, escalations)
    return result


def _write_escalations(sd: pathlib.Path, items: list[dict]) -> None:
    """追加升级行（同 (kind,target) 已存在 ⇒ 不重复追加，避免每轮刷屏）。"""
    if not items:
        return
    p = sd / "escalations.tsv"
    seen = {(r.get("kind", ""), r.get("target", "")) for r in _read_tsv(p)}
    if not p.is_file():
        _write(p, "\t".join(TSV_ESC) + "\n")
        seen = set()
    stamp = _now()
    for e in items:
        key = (e["kind"], e["target"])
        if key in seen:
            continue
        _append(p, "\t".join([stamp, e["kind"], e["target"], e["reason"], e["evidence"]]))
        seen.add(key)


def cmd_plan(a) -> int:
    sd = state_dir(a.state_dir)
    rows = read_status(sd)
    if not rows:
        rows = compute_status(DEFAULT_TIMEOUT, sd)     # 缺失则内部先跑 status（不 apply）
    if not rows:
        print(f"[plan] 读不到 {GOAL}", file=sys.stderr)
        return 2
    res = plan_batch(rows, a.cap, sd, graph_dir(a.state_dir),
                     write=(not a.dry_run))
    if a.json:
        print(json.dumps(res, ensure_ascii=False, indent=1))
    else:
        print(f"[plan] round={res['round']} fp={res['fp']} "
              f"batch={len(res['batch'])} skipped={len(res['skipped'])} "
              f"escalations={len(res['escalations'])}"
              f"{'（dry-run 不写盘）' if a.dry_run else ''}")
        for it in res["batch"]:
            print(f"  READY  {it['id']:<24} kind={it['kind']:<8} sc={it['sc']:<9} "
                  f"attempt={it['attempt']} dom={','.join(it['domains'])[:60]}")
        for s in res["skipped"]:
            print(f"  SKIP   {s['id']:<24} {s['why'][:110]}")
    if res["escalations"]:
        return 4
    if not res["batch"]:
        print("[plan] 无切片可派（空转轮候选）", file=sys.stderr)
        return 5
    return 0


# ---------------------------------------------------------------- ④ record
def cmd_record(a) -> int:
    sd = state_dir(a.state_dir)
    p = sd / "dispatches.tsv"
    rows = _read_tsv(p)
    # 回包首字段可写 `K-...-1#2`（label 形式）：落盘只存切片 id，attempt 单列，
    # 否则 dispatches 的 (task_id,attempt) 去重与 attempt 递增都会被双编码打断。
    a.id = (a.id or "").split("#")[0].strip() or a.id
    key = (a.id, str(a.attempt))
    if any((r.get("task_id"), r.get("attempt")) == key for r in rows):
        print(f"[record] 幂等丢弃：{a.id}#{a.attempt} 已落盘")
        return 6
    wave = _waves(sd) or {}
    item = next((b for b in wave.get("batch", []) if b.get("id") == a.id), {})
    sc = item.get("sc") or "-"
    if sc == "-":
        m = re.match(r"[KP]-AUTO-(SC-\d+-\d+)-\d+$", a.id or "")
        if m:
            sc = m.group(1)
    rnd = wave.get("round") or last_round(graph_dir(a.state_dir))
    if not p.is_file():
        _write(p, "\t".join(TSV_DISPATCH) + "\n")
    _append(p, "\t".join([_now(), str(rnd), a.id, str(a.attempt), sc,
                          a.agent or "-", _fp(), a.state, a.gate or "-",
                          a.evidence or "-"]))
    if not a.state_dir:      # --state-dir 时禁止写台账
        _append(变更记录, "\t".join([
            a.id, _now(), "dispatch", a.state,
            f"attempt={a.attempt} sc={sc} gate={a.gate or '-'}",
            a.agent or "-", a.evidence or "-"]))
    print(f"[record] {a.id}#{a.attempt} state={a.state} sc={sc} round={rnd}")
    return 0


# ---------------------------------------------------------------- ⑤ round
def _nodes_stats(gd: pathlib.Path | None = None) -> tuple[int, int]:
    """(Σ weight(kind=task 且 on_crit_path=1), criterion 条数)；文件缺失 ⇒ (-1, -1)。"""
    p = (gd or GRAPH) / "nodes.tsv"
    if not p.is_file():
        return -1, -1
    lines = [ln for ln in p.read_text(errors="ignore").splitlines()
             if ln.strip() and not ln.startswith("#")]
    if len(lines) < 2:
        return -1, -1
    hdr = lines[0].split("\t")
    idx = {n: i for i, n in enumerate(hdr)}
    need = ("kind", "weight", "on_crit_path")
    if any(k not in idx for k in need):
        return -1, -1
    weight = crit = 0
    for ln in lines[1:]:
        c = ln.split("\t")
        if len(c) <= max(idx[k] for k in need):
            continue
        if c[idx["kind"]] == "criterion":
            crit += 1
        elif c[idx["kind"]] == "task" and c[idx["on_crit_path"]] == "1":
            try:
                weight += int(c[idx["weight"]] or 0)
            except ValueError:
                weight += 1
    return weight, crit


def r_max(crit_fallback: int, gd: pathlib.Path | None = None) -> int:
    weight, crit = _nodes_stats(gd)
    if weight < 0:
        return 3 * crit_fallback
    return weight + 2 * crit


def _changelog_ops(sd: pathlib.Path) -> tuple[int, int]:
    """(本轮新增结构操作数, 当前 changelog 数据行数)；用内部 mark 记录已消费行数。"""
    if not 变更记录.is_file():
        return 0, 0
    rows = [ln for ln in 变更记录.read_text(errors="ignore").splitlines()
            if ln.strip() and not ln.startswith("#")]
    mark_p = sd / "changelog_mark.txt"
    try:
        mark = int(mark_p.read_text().strip() or 0)
    except (OSError, ValueError):
        mark = len(rows)          # 首轮以当前 changelog 为基线（历史结构操作不计入本轮）
    if mark > len(rows):
        mark = len(rows)
    n = 0
    for ln in rows[mark:]:
        f = ln.split("\t")
        if len(f) > 2 and f[2].strip() in STRUCT_OPS:
            n += 1
    return n, len(rows)


def _proposals() -> tuple[int, int]:
    if not PROPOSALS.is_dir():
        return 0, 0
    files = sorted(p for p in PROPOSALS.glob("*.tsv"))
    applied = sum(1 for p in files if p.name.endswith((".applied.tsv",)))
    incoming = sum(1 for p in files if not p.name.endswith(
        (".applied.tsv", ".rejected.tsv", ".rebased.tsv")))
    return incoming, applied


def _status_state(verdict: str) -> str:
    """实测 verdict → 快照态（green / red / blocked）；供 flips 与「新增 blocked」判定。"""
    if verdict in ("GREEN", "WAIVED"):
        return "green"
    if verdict == "BLOCKED":
        return "blocked"
    return "red"


def cmd_round(a) -> int:
    sd, gd = state_dir(a.state_dir), graph_dir(a.state_dir)
    notes: list[str] = []
    if not a.no_export and not a.dry_run:
        # 导出器幂等；`--state-dir` 时必须把产物也导到 DIR/graph（不得写 plan/ongoing/graph）
        argv = [sys.executable, "utils/wbs_graph_export.py"]
        if a.state_dir:
            argv += ["--out", str(gd)]
        try:
            p = subprocess.run(argv, cwd=ROOT, capture_output=True, text=True, timeout=600)
            if p.returncode != 0:
                tail = (p.stdout + p.stderr).strip().splitlines()
                notes.append(f"export rc={p.returncode} {tail[-1] if tail else ''}"[:160])
        except (OSError, subprocess.TimeoutExpired) as exc:
            notes.append(f"export 调用失败：{exc}")

    rows = compute_status(DEFAULT_TIMEOUT, sd)
    if not rows:
        print(f"[round] 读不到 {GOAL}", file=sys.stderr)
        return 2
    res = plan_batch(rows, DEFAULT_CAP, sd, gd, write=False)   # 内部 plan：不写 wave.json
    phi = sum(1 for r in rows if r["verdict"] not in ("GREEN", "WAIVED"))
    carry = carry_over()

    # 翻转增量：对比 status_prev（实测态；与 goal.tsv 的 --apply 解耦，否则空转误判）
    prev = {r.get("id"): r.get("status") for r in _read_tsv(gd / "status_prev.tsv")}
    flips: list[dict] = []
    blocked_new = 0
    cur = {}
    for r in rows:
        cur[r["id"]] = _status_state(r["verdict"])
        old = prev.get(r["id"])
        if old and old != cur[r["id"]]:
            flips.append({"round": res["round"], "criterion": r["id"],
                          "dir": "green" if cur[r["id"]] == "green" else "red"})
        if r["verdict"] == "BLOCKED" and old != "blocked":
            blocked_new += 1

    struct_ops, cl_rows = _changelog_ops(sd)
    prop_in, prop_applied = _proposals()
    progress = len(flips) + blocked_new
    phi_gap = phi
    rmax = r_max(len(rows), gd)
    round_no = res["round"]

    # 升级梯（计数/状态判据，不看时间）
    escalations: list[dict] = list(res["escalations"])
    for sc, cnt in oscillating(gd, flips).items():
        escalations.append({"kind": "oscillation", "target": sc,
                            "reason": f"最近 5 轮 dir=red {cnt} 次，必须 split/rewire",
                            "evidence": f"{gd}/flips.tsv"})
    if round_no > rmax:
        escalations.append({"kind": "rounds-exceeded", "target": "graph",
                            "reason": f"round={round_no} > R_max={rmax}",
                            "evidence": f"{gd}/rounds.tsv"})
    dstat = dispatch_stats(sd)
    for r in rows:
        att, done = dstat.get(r["id"], (0, False))
        if r["gap_class"] != "none" and att >= 2 and not done:
            escalations.append({"kind": "attempts-exhausted", "target": r["id"],
                                "reason": f"attempt={att} 仍 gap_class={r['gap_class']}",
                                "evidence": f"{sd}/dispatches.tsv"})

    out = {
        "round": round_no, "flips": len(flips), "blocked": blocked_new,
        "struct_ops": struct_ops, "carry_over": carry, "phi": phi_gap,
        "proposals_in": prop_in, "proposals_applied": prop_applied,
        "progress": progress, "r_max": rmax, "batch": len(res["batch"]),
        "skipped": res["skipped"], "escalations": escalations,
        "signoff_ready": _ready(rows, carry), "notes": notes,
    }

    if not a.dry_run:
        # rounds.tsv：末行号 +1；已有同号行则不重复追加
        existing = [r for r in _read_tsv(gd / "rounds.tsv")]
        nums = set()
        for r in existing:
            try:
                nums.add(int(r.get("round") or 0))
            except ValueError:
                pass
        if round_no not in nums:
            rp = gd / "rounds.tsv"
            if not rp.is_file():
                _write(rp, "\t".join(TSV_ROUNDS) + "\n")
            _append(rp, "\t".join(str(x) for x in [
                round_no, len(flips), blocked_new, struct_ops, carry, phi_gap,
                prop_in, prop_applied]))
        # 表头先落：无翻转也要有 flips.tsv，否则 §13.4 检查 8 的前置输入缺失。
        fp_p = gd / "flips.tsv"
        if not fp_p.is_file():
            _write(fp_p, "\t".join(TSV_FLIPS) + "\n")
        for f in flips:
            _append(fp_p, f"{f['round']}\t{f['criterion']}\t{f['dir']}")
        _write(gd / "status_prev.tsv", "\t".join(TSV_STATUS_PREV) + "\n" +
               "\n".join(f"{r['id']}\t{cur[r['id']]}" for r in rows) + "\n")
        _write(sd / "changelog_mark.txt", f"{cl_rows}\n")
        write_status(sd, rows)
        _write_escalations(sd, escalations)

    if a.json:
        print(json.dumps(out, ensure_ascii=False, indent=1))
    else:
        print(f"[round] round={round_no} phi={phi_gap} flips={len(flips)} "
              f"blocked={blocked_new} progress={progress} r_max={rmax} "
              f"carry_over={carry} struct_ops={struct_ops} "
              f"proposals={prop_in}/{prop_applied} batch={len(res['batch'])}"
              f"{'（dry-run 不写盘）' if a.dry_run else ''}")
        for n in notes:
            print(f"  note: {n}")
        for e in escalations:
            print(f"  ESCALATE {e['kind']:<20} {e['target']:<12} {e['reason'][:80]}")
        for s in res["skipped"]:
            print(f"  SKIP     {s['id']:<24} {s['why'][:100]}")

    if out["signoff_ready"]:
        return 0                     # 就绪只由 signoff 报 rc=3（round 的 rc 域 = 0/4/5）
    if escalations:
        return 4
    if progress == 0:
        if not a.dry_run:
            _write_replan(sd, rows)
            if not a.state_dir:
                _append(变更记录, "\t".join([
                    "goal.tsv", _now(), "idle-round", "idle",
                    f"round={round_no} phi={phi_gap} progress=0 ⇒ 只许结构操作",
                    "wbs_converge.py", "plan/ongoing/converge/replan.tsv"]))
        print(f"[round] 空转轮（round={round_no} progress=0）⇒ 写 replan 后只许结构操作")
        return 5
    return 0


def _write_replan(sd: pathlib.Path, rows: list[dict]) -> None:
    """空转轮：按缺口写重规划建议（op=replan，不改台账）。"""
    p = sd / "replan.tsv"
    if not p.is_file():
        _write(p, "\t".join(TSV_REPLAN) + "\n")
    stamp = _now()
    for r in rows:
        if r["gap_class"] not in ("code", "evidence", "spec"):
            continue
        op = "propose-plan" if r["gap_class"] == "spec" else "replan-reset"
        _append(p, "\t".join([stamp, op, r["id"],
                              f"round 无进展：verdict={r['verdict']} gap={r['gap_class']}"]))


# ---------------------------------------------------------------- signoff
def cmd_signoff(a) -> int:
    rows = compute_status(DEFAULT_TIMEOUT, DEFAULT_STATE)
    if not rows:
        print(f"[signoff] 读不到 {GOAL}", file=sys.stderr)
        return 2
    carry = carry_over()
    bad = [r for r in rows if r["verdict"] not in ("GREEN", "WAIVED")]
    mismatch = []
    if a.rev:
        mismatch = [r for r in rows if r["verdict"] == "GREEN"
                    and r["evidence_rev"] != a.rev]
    ready = not bad and carry == 0 and not mismatch
    if ready:
        print(f"SIGNOFF-READY  SC 全 ∈ {{pass,waived}}（实测 GREEN/WAIVED），"
              f"carry_over=0，evidence_rev={a.rev or '未指定'}")
        return 3
    print(f"[signoff] 未就绪：未绿 {len(bad)} 条"
          f"{'，carry_over=' + str(carry) if carry else ''}"
          f"{'，rev 不匹配 ' + str(len(mismatch)) if mismatch else ''}")
    for r in bad:
        print(f"  {r['id']:<9} {r['verdict']:<8} gap={r['gap_class']:<9} {r['note'][:100]}")
    for r in mismatch:
        print(f"  REV-MISMATCH {r['id']:<9} evidence_rev={r['evidence_rev']} != {a.rev}")
    return 4 if mismatch else 0


# ---------------------------------------------------------------- CLI
def main(argv=None) -> int:
    ap = argparse.ArgumentParser(
        prog="wbs_converge.py",
        description="Goal-driven Graph WBS 自动收敛驱动（§11.6，五步轮）")
    sub = ap.add_subparsers(dest="cmd", required=True)

    def add_state(p, with_dry=False):
        p.add_argument("--state-dir", default="",
                       help="全部产物写到该目录（含 graph/ 子目录），且不写台账/队列")

    p = sub.add_parser("status", help="① 判据实测 → converge/status.tsv")
    p.add_argument("--json", action="store_true")
    p.add_argument("--brief", action="store_true")
    p.add_argument("--apply", action="store_true")
    p.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT)
    add_state(p)
    p.set_defaults(fn=cmd_status)

    p = sub.add_parser("plan", help="② 缺口分类 → converge/wave.json")
    p.add_argument("--json", action="store_true")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--cap", type=int, default=DEFAULT_CAP)
    add_state(p)
    p.set_defaults(fn=cmd_plan)

    p = sub.add_parser("record", help="④ 回包记账 → converge/dispatches.tsv")
    p.add_argument("--id", required=True)
    p.add_argument("--attempt", type=int, required=True)
    p.add_argument("--state", required=True)
    p.add_argument("--evidence", default="")
    p.add_argument("--gate", default="")
    p.add_argument("--agent", default="")
    add_state(p)
    p.set_defaults(fn=cmd_record)

    p = sub.add_parser("round", help="⑤ 轮次结算 → graph/{rounds,flips,status_prev}.tsv")
    p.add_argument("--json", action="store_true")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--no-export", action="store_true")
    add_state(p)
    p.set_defaults(fn=cmd_round)

    p = sub.add_parser("signoff", help="签核谓词（rc=3 就绪；不自动 freeze）")
    p.add_argument("--rev", default="")
    p.set_defaults(fn=cmd_signoff)

    a = ap.parse_args(argv)
    try:
        return a.fn(a)
    except BrokenPipeError:
        return 2


if __name__ == "__main__":
    sys.exit(main())
