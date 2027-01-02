#!/usr/bin/env python3
"""wbs_autopilot.py —— `wbs_converge.py` 五步轮的无值守派发环（薄壳，不含判据）。

一轮 = status（判据实测/apply）→ plan（取 wave.json batch）→ spawn 切片 →
收末行四字段回包 → record 记账 → round（轮次结算）。退出码即控制流沿用
`utils/wbs_converge.py`：0 继续 | 2 环境/解析错 | 3 signoff 就绪 | 4 升级停派 |
5 空转轮 | 6 record 幂等。

本文件**只做编排**：
  - 判据/闸门/wave 全在 `utils/wbs_converge.py`（子进程调用，不 import 重算）；
  - 真正并发由调用方注入（eval 里传全局 `agent()` / `wait()`），故 `drive()` 可在
    单测里用假 spawn/wait 完整驱动；
  - 全程零交互：不读标准输入、无确认提示，子进程一律 `stdin=DEVNULL` + `timeout`；
  - 日志只走 `emit` 回调（默认 `print`）。

用法（真实派发只能从 eval 注入后端发起）：
    uv run --no-project python utils/wbs_autopilot.py --paper    # 只打印命令序列，不派发、不写盘

`drive()` 契约：
    async def drive(spawn, wait_all, *, root=None, converge_cmd=None, max_rounds=8,
                    cap=6, timeout=1800, emit=print, record_fn=None,
                    state_dir=None) -> dict
    spawn(prompt, label=...) -> handle；wait_all(handles, raise_errors=False) -> list
    record_fn(**kw) -> rc（缺省走子进程 `record`）
    root 缺省 = 仓库根；显式给出时同时用作 cwd 与 `--state-dir`（隔离状态根，自测用；
    注意真 `converge status --apply` 在 `--state-dir` 下按设计返回 rc=2，属预期的环境错）
    返回字典键：status / rounds / dispatched / recorded / unparsed / errors /
                 last_rc / receipts（另有 duplicates / idle_rounds / reason 等附加键）
"""
from __future__ import annotations

import argparse
import inspect
import json
import pathlib
import re
import shlex
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
REPO_ROOT = HERE.parent
CONVERGE = HERE / "wbs_converge.py"

# 停手状态（drive 的返回值域）
ST_SIGNOFF = "signoff"
ST_ENV = "env-error"
ST_ESC = "escalated"
ST_MAX = "max-rounds"

RC_OK, RC_ENV, RC_SIGNOFF, RC_ESC, RC_IDLE, RC_DUP = 0, 2, 3, 4, 5, 6

RECEIPT_RE = re.compile(r"^(?P<id>.+?)#(?P<att>\d+)$")

_TEXT_KEYS = ("last_line", "raw", "text", "output", "result", "data", "message")


# ---------------------------------------------------------------- 小工具
def _emit_default(msg: str) -> None:
    print(msg, flush=True)


def _converge_cmd(converge_cmd, base: pathlib.Path) -> list[str]:
    """规范化 converge 命令前缀：str ⇒ shlex 切分；缺省 ⇒ 本解释器跑仓库内脚本。"""
    if converge_cmd is None:
        return [sys.executable, str(CONVERGE)]
    if isinstance(converge_cmd, str):
        return shlex.split(converge_cmd)
    return [str(x) for x in converge_cmd]


def _run(cmd: list[str], cwd: pathlib.Path, timeout: int) -> tuple[int, str, str]:
    """非交互跑一条子进程：stdin 关闭、有超时；超时/OSError 折算 rc=2。"""
    try:
        r = subprocess.run(cmd, cwd=str(cwd), stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout or "", r.stderr or ""
    except subprocess.TimeoutExpired:
        return RC_ENV, "", f"timeout after {timeout}s"
    except OSError as exc:
        return RC_ENV, "", f"OSError: {exc}"


def _json_or_none(text: str):
    try:
        return json.loads(text)
    except (json.JSONDecodeError, TypeError):
        return None


def _result_text(res) -> str:
    """把 wait_all 的返回值（str/dict/异常/嵌套）压成一段文本。"""
    if res is None or isinstance(res, BaseException):
        return ""
    if isinstance(res, str):
        return res
    if isinstance(res, dict):
        for k in _TEXT_KEYS:
            if k in res:
                t = _result_text(res[k])
                if t:
                    return t
        return json.dumps(res, ensure_ascii=False)
    if isinstance(res, (list, tuple)):
        for x in res:
            t = _result_text(x)
            if t:
                return t
        return ""
    return str(res)


def parse_receipt(text: str) -> dict | None:
    """解析末行四字段回包（TAB 分隔）：`K-id#attempt<TAB>state<TAB>evidence<TAB>gate`。

    容忍前后空白/多余行：自末行向上找第一个四字段且首字段匹配 `id#attempt` 的行。
    """
    for ln in reversed([x.rstrip() for x in (text or "").splitlines() if x.strip()]):
        f = [x.strip() for x in ln.split("\t")]
        if len(f) < 4:
            continue
        m = RECEIPT_RE.match(f[0])
        if not m:
            continue
        state = f[1]
        if not state:
            continue
        return {"key": f[0], "id": m.group("id"), "label": f[0],
                "attempt": int(m.group("att")), "state": state,
                "evidence": f[2], "gate": f[3]}
    return None


def _record_args(rc: dict, item: dict) -> list[str]:
    args = ["record", "--id", rc["id"], "--attempt", str(rc["attempt"]),
            "--state", rc["state"]]
    if rc["evidence"] and rc["evidence"] != "-":
        args += ["--evidence", rc["evidence"]]
    if rc["gate"] and rc["gate"] != "-":
        args += ["--gate", rc["gate"]]
    owner = str(item.get("owner") or "").strip()
    if owner and owner != "-":
        args += ["--agent", owner]
    return args


async def _wait(wait_all, handles):
    """最小适配：先试 `raise_errors=False`，签名不接受则回退单参；async 后端（eval 的 `wait`）要 await。"""
    try:
        r = wait_all(handles, raise_errors=False)
    except TypeError:
        r = wait_all(handles)
    if inspect.isawaitable(r):
        r = await r
    return r


class _Ctx:
    """一次 drive 的不可变配置 + 可变计数（只本文件用）。"""

    def __init__(self, cmd, base, state_dir, timeout, emit):
        self.cmd = cmd
        self.base = base
        self.state_dir = state_dir
        self.timeout = timeout
        self.emit = emit

    def full(self, args: list[str]) -> list[str]:
        tail = ["--state-dir", str(self.state_dir)] if self.state_dir else []
        return self.cmd + list(args) + tail

    def run(self, args: list[str]) -> tuple[int, str, str]:
        return _run(self.full(args), self.base, self.timeout)


# ---------------------------------------------------------------- 主循环
async def drive(spawn, wait_all, *, root=None, converge_cmd=None, max_rounds: int = 8,
                cap: int = 6, timeout: int = 1800, emit=_emit_default,
                record_fn=None, state_dir=None) -> dict:
    """无人值守跑 status→plan→spawn→record→round，直到 signoff/升级/轮数上限。"""
    base = pathlib.Path(root).resolve() if root else REPO_ROOT
    # 显式 root ⇒ 默认把它当状态根（自测零污染）；显式 state_dir 优先。
    sd = pathlib.Path(state_dir).resolve() if state_dir else (
        base if root else None)
    ctx = _Ctx(_converge_cmd(converge_cmd, base), base, sd, timeout, emit)

    rounds = 0
    dispatched = 0
    recorded = 0
    unparsed = 0
    duplicates = 0
    idle_rounds = 0
    idle_streak = 0
    last_rc = RC_OK
    seen: set[tuple[str, int]] = set()
    errors: list[dict] = []
    receipts: list[dict] = []

    def snap(status: str, **extra) -> dict:
        out = {"status": status, "rounds": rounds, "dispatched": dispatched,
               "recorded": recorded, "unparsed": unparsed, "errors": errors,
               "last_rc": last_rc, "receipts": receipts,
               "duplicates": duplicates, "idle_rounds": idle_rounds,
               "root": str(base), "state_dir": str(sd) if sd else None}
        out.update(extra)
        return out

    def env_error(stage: str, rc: int, detail: str = "") -> dict:
        emit(f"[autopilot] {stage} rc={rc} ⇒ 环境/解析错误停手"
             f"{('：' + detail) if detail else ''}")
        return snap(ST_ENV, rc=rc, stage=stage, reason=detail or f"{stage}-rc{rc}")

    def escalate(reason: str, stage: str, rc: int = 0, **extra) -> dict:
        emit(f"[autopilot] 升级停派（{reason}）")
        return snap(ST_ESC, reason=reason, stage=stage, rc=rc, **extra)

    emit(f"[autopilot] 起点 root={base} state={sd or '(默认)'} cap={cap} "
         f"max_rounds={max_rounds} timeout={timeout}s")

    while rounds < max_rounds:
        rounds += 1
        emit(f"[autopilot] ── round {rounds}/{max_rounds}")

        # ① status --apply --json
        # --state-dir/root 是沙箱根：沙箱下 converge 禁止 --apply（不得写 goal.tsv）
        rc, out, err = ctx.run(["status", "--json"] + ([] if sd else ["--apply"]))
        last_rc = rc
        if rc == RC_SIGNOFF:
            emit("[autopilot] status 报 signoff 就绪")
            return snap(ST_SIGNOFF, reason="status-ready")
        if rc != RC_OK:
            return env_error("status", rc, err.strip()[:200])
        st = _json_or_none(out)
        if isinstance(st, dict) and isinstance(st.get("summary"), dict):
            s = st["summary"]
            emit(f"[autopilot] status green={s.get('green')} gaps={s.get('gaps')}")

        # ② plan --json --cap N
        rc, out, err = ctx.run(["plan", "--json", "--cap", str(cap)])
        last_rc = rc
        if rc == RC_IDLE:
            idle_rounds += 1
            idle_streak += 1
            emit(f"[autopilot] plan 空转（连续 {idle_streak}）")
            if idle_streak >= 2:
                return escalate("idle-rounds", "plan", rc)
            continue
        if rc == RC_ESC:
            return escalate("plan-escalation", "plan", rc)
        if rc != RC_OK:
            return env_error("plan", rc, (err or out).strip()[:200])
        wave = _json_or_none(out)
        if not isinstance(wave, dict):
            return env_error("plan", rc, "wave.json 不是合法 JSON")
        batch = [b for b in (wave.get("batch") or []) if isinstance(b, dict) and b.get("prompt")]
        if not batch:
            idle_rounds += 1
            idle_streak += 1
            emit(f"[autopilot] plan 无切片（连续 {idle_streak}）")
            if idle_streak >= 2:
                return escalate("idle-rounds", "plan", rc)
            continue
        idle_streak = 0
        emit(f"[autopilot] 本批 {len(batch)} 条："
             f"{', '.join(str(b.get('id')) for b in batch)}")

        # ③ spawn（单条失败不中断整轮）
        spawned: list[tuple[dict, object]] = []
        failed_items: list[dict] = []
        for item in batch:
            name = str(item.get("id") or "slice")
            try:
                try:
                    h = spawn(item["prompt"], label=name)
                except TypeError:
                    h = spawn(item["prompt"])
                if inspect.isawaitable(h):      # spawn 后端可能是 async
                    h = await h
            except Exception as exc:                      # noqa: BLE001 —— 单条隔离
                failed_items.append(item)
                errors.append({"round": rounds, "id": name, "kind": "spawn-error",
                               "detail": f"{type(exc).__name__}: {exc}"[:200]})
                emit(f"[autopilot] spawn 失败 {name}：{type(exc).__name__}")
                continue
            dispatched += 1
            spawned.append((item, h))

        # ④ 收结果 → ⑤ record
        results: list = []
        if spawned:
            handles = [h for _, h in spawned]
            try:
                results = list(await _wait(wait_all, handles) or [])
            except Exception as exc:                      # noqa: BLE001
                errors.append({"round": rounds, "id": "-", "kind": "wait-error",
                               "detail": f"{type(exc).__name__}: {exc}"[:200]})
                emit(f"[autopilot] wait_all 失败：{type(exc).__name__} ⇒ 全批 unparsed")
                results = []
        if len(results) < len(spawned):
            results += [None] * (len(spawned) - len(results))

        for (item, _h), res in zip(spawned, results):
            name = str(item.get("id") or "-")
            rcp = parse_receipt(_result_text(res))
            if rcp is None:
                unparsed += 1
                errors.append({"round": rounds, "id": name, "kind": "unparsed",
                               "detail": "末行不是四字段回包"})
                emit(f"[autopilot] unparsed {name}")
                continue
            key = (rcp["label"], rcp["attempt"])
            if key in seen:
                duplicates += 1
                emit(f"[autopilot] 重复回包忽略 {rcp['label']}")
                continue
            seen.add(key)
            rrc = _record(ctx, record_fn, rcp, item)
            if rrc == RC_OK:
                recorded += 1
                receipts.append({"round": rounds, **rcp, "rc": rrc})
                emit(f"[autopilot] record {rcp['label']} state={rcp['state']}")
            elif rrc == RC_DUP:
                duplicates += 1
                receipts.append({"round": rounds, **rcp, "rc": rrc, "idempotent": True})
                emit(f"[autopilot] record 幂等丢弃 {rcp['label']}")
            else:
                errors.append({"round": rounds, "id": rcp["label"], "kind": "record-rc",
                               "detail": f"rc={rrc}"})
                emit(f"[autopilot] record 失败 {rcp['label']} rc={rrc}")

        for item in failed_items:
            rcp = {"label": f"{item.get('id')}#{item.get('attempt', 1)}",
                   "attempt": int(item.get("attempt") or 1), "state": "failed",
                   "evidence": "", "gate": ""}
            key = (rcp["label"], rcp["attempt"])
            if key in seen:
                continue
            seen.add(key)
            rrc = _record(ctx, record_fn, rcp, item)
            if rrc in (RC_OK, RC_DUP):
                recorded += 1
                receipts.append({"round": rounds, **rcp, "rc": rrc})
            else:
                errors.append({"round": rounds, "id": rcp["label"],
                               "kind": "record-rc", "detail": f"rc={rrc}"})

        # ⑥ round --json
        rc, out, err = ctx.run(["round", "--json"])
        last_rc = rc
        if rc == RC_SIGNOFF:
            emit("[autopilot] round 报 signoff 就绪")
            return snap(ST_SIGNOFF, reason="round-ready")
        if rc == RC_ESC:
            return escalate("round-escalation", "round", rc)
        if rc == RC_IDLE:
            idle_rounds += 1
            idle_streak += 1
            emit(f"[autopilot] round 空转（连续 {idle_streak}）")
            if idle_streak >= 2:
                return escalate("idle-rounds", "round", rc)
            continue
        if rc != RC_OK:
            return env_error("round", rc, (err or out).strip()[:200])
        idle_streak = 0

    emit(f"[autopilot] 达到轮数上限 {max_rounds} ⇒ 停手")
    return snap(ST_MAX, reason="max-rounds")


def _record(ctx: _Ctx, record_fn, rcp: dict, item: dict) -> int:
    """写一条 dispatch 记账；record_fn 缺省走 converge 子进程。"""
    if record_fn is not None:
        kw = {"id": rcp["label"], "attempt": rcp["attempt"], "state": rcp["state"],
              "evidence": rcp["evidence"], "gate": rcp["gate"],
              "agent": str(item.get("owner") or "-")}
        try:
            return int(record_fn(**kw))
        except TypeError:
            return int(record_fn(rcp["label"], rcp["attempt"], rcp["state"]))
        except Exception:                                  # noqa: BLE001
            return RC_ENV
    rc, _out, _err = ctx.run(_record_args(rcp, item))
    return rc


# ---------------------------------------------------------------- CLI（--paper）
def _paper(cap: int, max_rounds: int, timeout: int, root: pathlib.Path,
           converge_cmd) -> int:
    """打印将要执行的 converge 命令序列：不 spawn、不写盘、不跑子进程。"""
    cmd = _converge_cmd(converge_cmd, root)
    sd = ["--state-dir", str(root)] if root != REPO_ROOT else []
    lines = [
        "# wbs_autopilot 派发序列（--paper 只读预览；未 spawn、未写盘）",
        f"# root: {root}",
        f"# cap={cap} max_rounds={max_rounds} timeout={timeout}s",
    ]
    for n in range(1, max_rounds + 1):
        lines += [
            f"# ── round {n}",
            "  " + shlex.join(cmd + ["status", "--apply", "--json"] + sd)
            + "   # rc3⇒signoff；rc2⇒env-error",
            "  " + shlex.join(cmd + ["plan", "--json", "--cap", str(cap)] + sd)
            + "   # rc5⇒空转(连2停)；rc4⇒升级；rc0⇒取 batch",
            "  spawn(item['prompt'], label=item['id'])  # 每批 ≤ cap 条",
            "  " + shlex.join(cmd + ["record", "--id", "<K-id#n>", "--attempt", "<n>",
                                    "--state", "<state>", "--evidence", "<path>",
                                    "--gate", "<gate>", "--agent", "<name>"] + sd)
            + "   # rc6⇒幂等已记录",
            "  " + shlex.join(cmd + ["round", "--json"] + sd)
            + "   # rc3⇒signoff；rc4⇒升级；rc5⇒空转；rc0⇒下一轮",
        ]
    lines.append("# 停手：signoff | escalated | max-rounds | env-error")
    print("\n".join(lines))
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="wbs_converge 五步轮的无值守派发环")
    ap.add_argument("--paper", action="store_true",
                    help="只打印将要执行的 converge 命令序列（不派发、不写盘）")
    ap.add_argument("--root", default=str(REPO_ROOT))
    ap.add_argument("--cap", type=int, default=6)
    ap.add_argument("--max-rounds", type=int, default=8)
    ap.add_argument("--timeout", type=int, default=1800)
    ap.add_argument("--converge-cmd", default=None)
    a = ap.parse_args(argv)

    if a.paper:
        return _paper(a.cap, a.max_rounds, a.timeout, pathlib.Path(a.root).resolve(),
                      a.converge_cmd)
    print("[autopilot] 真实派发需在 eval 内注入 spawn/wait："
          "await drive(agent, wait, ...)；CLI 仅提供 --paper 预览", file=sys.stderr)
    return RC_ENV


if __name__ == "__main__":
    sys.exit(main())
