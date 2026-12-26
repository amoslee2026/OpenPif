#!/usr/bin/env python3
"""gen_readme_status.py — 渲染 README 的 Performance/Timing 标记块。

**单一来源**：`reports/status/public_status.json`（由 `utils/update_public_status.py`
从显式指定的测量工件写入，带 source/sha256/rev）。本脚本不扫 `logs/`，避免把调试
跑分或异构 summary 当成发布口径。

用法:
  uv run --no-project python utils/gen_readme_status.py --file README.md
  uv run --no-project python utils/gen_readme_status.py --stdout
  uv run --no-project python utils/gen_readme_status.py --self-test   # 坏输入回落路径自测

退出码: 0 = 已写入（数据缺失时写“not updated”；坏字段写 “invalid status” 行并把
原因打到 stderr，发布流程据此打 WARN）；2 = README 缺标记块/IO 错误。
"""

from __future__ import annotations

import argparse
import json
import re
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from update_public_status import timing_metrics  # deterministic block-level Fmax calculation

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STATUS = os.path.join(ROOT, "reports/status/public_status.json")
BEGIN = "<!-- AUTO:PERF-TIMING:BEGIN -->"
END = "<!-- AUTO:PERF-TIMING:END -->"

STATIC_TAIL = []

PERF_LABEL = "CoreMark (official methodology)"
LLM_LABEL = "CoreMark (LLM-written assembly track)"
TIMING_LABEL = "Achievable frequency (current synthesis, block-level)"
STATUS_REL = "reports/status/public_status.json"


def _load_status(path: str = STATUS) -> dict:
    try:
        with open(path, encoding="utf-8") as fh:
            d = json.load(fh)
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def _fmt_ps(v: float) -> str:
    return f"{float(v):+.0f} ps"


def _invalid_row(label: str, exc: Exception) -> str:
    """坏字段的回落行：README 仍可发布，原因写 stderr（publish 侧打 WARN 时能看到）。

    `|`、换行会破坏 Markdown 表格，必须先转义再拼进行里。
    """
    why = str(exc).replace("\\", "\\\\").replace("|", "\\|").replace("\n", " ").replace("\r", " ")
    print(f"gen_readme_status: {label}: invalid status: {type(exc).__name__}: {why}",
          file=sys.stderr)
    return (f"| {label} | **invalid status** — `{STATUS_REL}` "
            f"rejected the entry ({type(exc).__name__}: {why}) |")


def _coremark_row(st: dict, key: str, label: str, extra: str = "") -> str:
    cm = st.get(key)
    if not isinstance(cm, dict):
        return f"| {label} | not updated yet (`{STATUS_REL}`) |"
    # 类型/缺字段/空值都算坏输入：publish_public.sh 会打 WARN 后照发布，回落行必须可读。
    try:
        cycles = int(cm["cycles"])
        iters = cm.get("iters")
        mhz = float(cm["mhz"])
        crc = "CRC validated" if cm.get("crc_ok") else f"**CRC MISMATCH ({cm.get('crc')})**"
        elf = cm.get("elf") or "n/a"
        when = cm.get("measured_at", "unknown")
        rev = cm.get("rev")
        rev_note = f"; rev `{rev[:12]}`" if rev else ""
    except (TypeError, ValueError, KeyError) as exc:
        return _invalid_row(label, exc)
    note = f"; {extra}" if extra else ""
    return (
        f"| {label} | **{cycles:,} cycles"
        f"{f' @ {iters} iterations' if iters else ''} → {mhz:.4f} CoreMark/MHz**"
        f" ({crc}; `{elf}`; measured {when}{rev_note}{note}) |"
    )


def perf_row(st: dict) -> str:
    return _coremark_row(st, "coremark", PERF_LABEL)


def llm_perf_row(st: dict) -> str:
    return _coremark_row(st, "coremark_llm", LLM_LABEL, "hand-written hot kernels; not official-eligible")


def coremark_pro_row(st: dict) -> str:
    cp = st.get("coremark_pro")
    if not isinstance(cp, dict):
        return "| CoreMark-PRO | not updated by this block (see reports/experiment/ and testbenchs/) |"
    try:
        status = str(cp.get("status", "unknown")).upper()
        cycles = int(cp["cycles"])
        retired = int(cp["retired"])
        ipc = float(cp["ipc"])
        tohost = cp.get("tohost")
        label = cp.get("label") or "CoreMark-PRO suite probe"
        elf = cp.get("elf") or "n/a"
        when = cp.get("measured_at", "unknown")
        rev = cp.get("rev")
        rev_note = f"; rev `{rev[:12]}`" if rev else ""
        detail = (
            f"{cycles:,} cycles, {retired:,} retired, IPC {ipc:.4f}, "
            f"tohost {tohost}; `{elf}`; measured {when}{rev_note}"
        )
        errors = cp.get("error_markers") or []
        if errors:
            detail += f"; error markers: {len(errors)}"
        return f"| CoreMark-PRO ({label}) | **{status}** — {detail} |"
    except (TypeError, ValueError, KeyError) as exc:
        return _invalid_row("CoreMark-PRO", exc)


def timing_row(st: dict) -> str:
    tm = st.get("timing")
    if not isinstance(tm, dict) or not tm.get("blocks"):
        return (
            f"| {TIMING_LABEL} | "
            "not updated yet (`reports/status/public_status.json`) |"
        )
    # Keep rendering the current synthesis estimate even when top/PT signoff is pending;
    # only fall back to pending when no valid block timing exists.
    try:
        period = float(tm.get("period_ps", 400))
        metrics = timing_metrics(tm["blocks"], period)
        when = tm.get("generated_at", "unknown")
        if not metrics["valid"]:
            return (
                f"| {TIMING_LABEL} | **pending/incomplete** — no valid block-level "
                f"timing yet (status updated {when}) |"
            )
        wns = float(metrics["limiting_wns_ps"])
        limit_block = metrics["limiting_block"]
        if metrics["target_met"]:
            freq = f"**≥{1000.0 / period:.2f} GHz**"
        else:
            freq = f"**≈{metrics['fmax_ghz']:.2f} GHz**"
        detail = (
            f"limiting `{limit_block}` WNS {_fmt_ps(wns)} @ {period:.0f} ps "
            f"(effective period {metrics['effective_period_ps']:.1f} ps)"
        )
        invalid = metrics.get("invalid_blocks") or []
        if invalid:
            detail += f"; incomplete `{'`, `'.join(invalid)}`"
        if tm.get("status") == "pending":
            detail += "; top/PT signoff pending"
    except (TypeError, ValueError, KeyError, AttributeError) as exc:
        return _invalid_row(TIMING_LABEL, exc)
    return f"| {TIMING_LABEL} | {freq} — {detail}; generated {when} |"


def render(path: str = STATUS) -> str:
    st = _load_status(path)
    return "\n".join([
        BEGIN,
        "",
        "| Metric | Value |",
        "|---|---|",
        "| Target frequency | **2.5 GHz (400 ps)** at TSMC N6, multi-Vt |",
        timing_row(st),
        perf_row(st),
        llm_perf_row(st),
        coremark_pro_row(st),
        *STATIC_TAIL,
        "",
        END,
    ])


def _self_test() -> int:
    """最小自测：坏字段必须回落成 invalid status 行并在 stderr 说明原因。

    只写临时目录（不碰仓库文件），可安全跑在 CI / 发布前。
    """
    import contextlib
    import io
    import tempfile

    bad = {
        "coremark": {"cycles": "not-a-number", "mhz": 7.1},
        "coremark_llm": {"cycles": "not-a-number", "mhz": 7.1},
        "timing": {"blocks": [{"block": "exec", "wns_ps": "high"}], "period_ps": 400},
    }
    good = {
        "coremark": {"cycles": 1396357, "mhz": 7.1615, "crc_ok": True, "elf": "coremark.elf"},
        "coremark_llm": {"cycles": 1291992, "mhz": 7.74, "crc_ok": True,
                         "elf": "coremark-10.elf"},
        "timing": {"blocks": [{"block": "exec", "wns_ps": 3.3}], "period_ps": 400,
                   "required_ps": 328.5},
    }
    negative = {
        "coremark": good["coremark"],
        "coremark_llm": good["coremark_llm"],
        "timing": {
            "blocks": [{"block": "fetch", "wns_ps": -94.8},
                       {"block": "lsu", "valid": False, "wns_ps": None}],
            "period_ps": 400, "required_ps": 328.5, "status": "pending",
        },
    }
    fails = []
    with tempfile.TemporaryDirectory() as td:
        for name, data in (("bad", bad), ("good", good), ("negative", negative)):
            p = os.path.join(td, f"{name}.json")
            with open(p, "w", encoding="utf-8") as fh:
                json.dump(data, fh)
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                block = render(p)
            if name == "bad":
                if block.count("invalid status") != 3:
                    fails.append("bad input: expected three invalid-status rows")
                for label in (PERF_LABEL, LLM_LABEL, TIMING_LABEL):
                    if label not in err.getvalue():
                        fails.append(f"bad input: stderr misses {label}")
            elif "invalid status" in block:
                fails.append(f"{name} input: unexpected invalid-status row")
            elif name == "negative":
                if "≈2.02 GHz" not in block or "limiting `fetch`" not in block:
                    fails.append("negative input: expected ≈2.02 GHz limiting fetch")
                if "incomplete `lsu`" not in block or "top/PT signoff pending" not in block:
                    fails.append("negative input: expected invalid-block and top/PT pending notes")
    for f in fails:
        print(f"gen_readme_status --self-test: FAIL: {f}", file=sys.stderr)
    if not fails:
        print("gen_readme_status --self-test: OK "
              "(bad input -> invalid status rows + stderr reason; good input clean)")
    return 1 if fails else 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--file", default=os.path.join(ROOT, "README.md"))
    ap.add_argument("--status", default=STATUS, help=f"状态 JSON（默认 <repo>/{STATUS_REL}）")
    ap.add_argument("--stdout", action="store_true")
    ap.add_argument("--self-test", action="store_true",
                    help="用临时坏 JSON 跑一次回落路径（不写仓库文件）")
    args = ap.parse_args()

    if args.self_test:
        return _self_test()

    block = render(args.status)
    if args.stdout:
        print(block)
        return 0

    try:
        text = open(args.file, encoding="utf-8").read()
    except OSError as exc:
        print(f"gen_readme_status: cannot read {args.file}: {exc}", file=sys.stderr)
        return 2
    if BEGIN not in text or END not in text:
        print(f"gen_readme_status: markers missing in {args.file}", file=sys.stderr)
        return 2
    new = re.sub(
        re.escape(BEGIN) + r".*?" + re.escape(END),
        lambda _m: block,
        text,
        flags=re.S,
    )
    with open(args.file, "w", encoding="utf-8") as fh:
        fh.write(new)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
