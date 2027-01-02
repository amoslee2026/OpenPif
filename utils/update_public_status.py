#!/usr/bin/env python3
"""update_public_status.py — 用**显式指定的测量工件**更新 README 状态单一来源。

为什么不是扫 latest/：`logs/` 里有大量异构测量（不同 ELF/配置/commit），
自动挑“最新”很容易把调试跑分当成发布口径。这里要求调用者明确给出工件路径，
并把 provenance（源路径、sha256、测量时间、可选的 RTL rev）一起固化到
`reports/status/public_status.json`；`gen_readme_status.py` 只渲染这份文件。

用法:
  uv run --no-project python utils/update_public_status.py \
      --coremark logs/perf/rtl/latest/coremark.json \
      [--coremark-llm logs/perf/rtl/asm10-postfix/coremark.json] \
      [--timing logs/status/timing_blocks.json] [--rev <sha>]

退出码: 0 = 已写入；1 = 输入不可用；2 = 用法错误。
"""

from __future__ import annotations

import argparse
import datetime as _dt
import hashlib
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "reports/status/public_status.json")


def _sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _now() -> str:
    return _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _load(path: str) -> dict:
    with open(path, encoding="utf-8") as fh:
        d = json.load(fh)
    if not isinstance(d, dict):
        raise ValueError("top-level must be an object")
    return d


def coremark_block(path: str, rev: str | None) -> dict:
    d = _load(path)
    for k in ("cycles", "iters", "crc_ok"):
        if k not in d:
            raise ValueError(f"{path}: missing {k}")
    score = d.get("score", d.get("cm_per_mhz"))
    if score is None:
        raise ValueError(f"{path}: missing score/cm_per_mhz")
    return {
        "cycles": int(d["cycles"]),
        "iters": int(d["iters"]),
        "mhz": float(score),
        "crc_ok": bool(d["crc_ok"]),
        "crc": d.get("crc"),
        "elf": os.path.basename(str(d.get("elf", ""))),
        "measured_at": d.get("date") or _now(),
        "source": os.path.relpath(path, ROOT),
        "source_sha256": _sha256(path),
        "rev": rev,
    }


def timing_metrics(blocks: list, period_ps: float) -> dict:
    """Deterministic block-level achievable-frequency metrics.

    Uses only valid blocks with a numeric WNS and the target clock period:
    effective period = period_ps - min(worst_wns_ps, 0).  Positive worst slack
    means the configured target is met (fmax reported as >= target).  Invalid
    blocks are reported separately and never silently treated as met.
    `required_ps` (data-path budget) is NOT a clock period and is not used here.
    """
    valid: list[tuple[float, str]] = []
    invalid: list[str] = []
    for b in blocks:
        if not isinstance(b, dict):
            continue
        name = str(b.get("block", "?"))
        if not b.get("valid", True) or b.get("wns_ps") is None:
            invalid.append(name)
            continue
        try:
            wns_ps = float(b["wns_ps"])
        except (TypeError, ValueError) as exc:
            raise ValueError(f"block {name}: invalid wns_ps {b['wns_ps']!r}") from exc
        if wns_ps != wns_ps or wns_ps in (float("inf"), float("-inf")):
            raise ValueError(f"block {name}: non-finite wns_ps {b['wns_ps']!r}")
        valid.append((wns_ps, name))
    if not valid:
        return {
            "metric": "block_level_fmax",
            "valid": False,
            "period_ps": float(period_ps),
            "limiting_block": None,
            "limiting_wns_ps": None,
            "effective_period_ps": None,
            "fmax_ghz": None,
            "target_met": False,
            "invalid_blocks": invalid,
        }
    wns_ps, limiting = min(valid, key=lambda item: (item[0], item[1]))
    effective_period_ps = float(period_ps) - min(wns_ps, 0.0)
    return {
        "metric": "block_level_fmax",
        "valid": True,
        "period_ps": float(period_ps),
        "limiting_block": limiting,
        "limiting_wns_ps": wns_ps,
        "effective_period_ps": effective_period_ps,
        "fmax_ghz": 1000.0 / effective_period_ps if effective_period_ps > 0 else None,
        "target_met": bool(wns_ps >= 0),
        "invalid_blocks": invalid,
    }


def coremark_pro_block(path: str, rev: str | None, label: str | None = None) -> dict:
    """Accept a Verilator run_core_rtl result.json as CoreMark-PRO smoke evidence."""
    d = _load(path)
    for k in ("status", "cycles", "retired", "ipc", "tohost"):
        if k not in d:
            raise ValueError(f"{path}: missing {k}")
    uart = str(d.get("uart") or "")
    done = [line for line in uart.splitlines() if line.startswith("-- Done:")]
    errors = [line for line in uart.splitlines() if ":ERRORS=" in line]
    return {
        "status": str(d["status"]),
        "reason": d.get("reason"),
        "label": label or d.get("label") or "CoreMark-PRO suite probe",
        "cycles": int(d["cycles"]),
        "retired": int(d["retired"]),
        "ipc": float(d["ipc"]),
        "tohost": d.get("tohost"),
        "done_markers": len(done),
        "error_markers": errors,
        "elf": os.path.basename(str(d.get("elf", ""))),
        "elf_sha256": d.get("elf_sha256"),
        "measured_at": d.get("date") or _now(),
        "source": os.path.relpath(path, ROOT),
        "source_sha256": _sha256(path),
        "rev": rev,
    }


def _prov_fields(obj: dict) -> dict:
    """Carry status schema v2 provenance; absent fields stay explicit null/unknown."""
    prov = obj.get("provenance")
    if not isinstance(prov, dict):
        prov = {}
    out = {}
    for key in ("config", "defines", "sdc_file", "sdc_sha256", "constraint_track"):
        val = obj.get(key)
        out[key] = prov.get(key) if val is None else val
    status = obj.get("provenance_status")
    if status is None:
        status = prov.get("provenance_status")
    out["provenance_status"] = "unknown" if status is None else status
    note = obj.get("provenance_note")
    if note is None:
        note = prov.get("provenance_note")
    if note is not None:
        out["provenance_note"] = note
    return out


def timing_block(path: str, rev: str | None) -> dict:
    d = _load(path)
    blocks = d.get("blocks")
    if not isinstance(blocks, list):
        raise ValueError(f"{path}: missing blocks[]")
    keep = []
    for b in blocks:
        if not isinstance(b, dict):
            continue
        row = {
            "block": str(b.get("block", "?")),
            "valid": bool(b.get("valid", True)),
            "wns_ps": None if b.get("wns_ps") is None else float(b["wns_ps"]),
            "levels": b.get("levels"),
            "area_um2": b.get("area_um2"),
            "top_path": b.get("top_path"),
            "reason": b.get("reason"),
        }
        row.update(_prov_fields(b))
        if isinstance(b.get("provenance"), dict):
            row["provenance"] = b["provenance"]
        keep.append(row)
    period_ps = float(d.get("period_ps", 400))
    out = {
        "schema": "openpif.status.timing.v2",
        "schema_version": 2,
        "period_ps": period_ps,
        "required_ps": float(d.get("required_ps", 328.5)),
        "generated_at": d.get("generated_at", _now()),
        "blocks": keep,
        "source": os.path.relpath(path, ROOT),
        "source_sha256": _sha256(path),
        "rev": rev,
        "status": d.get("status", "pending"),
    }
    out.update(_prov_fields(d))
    for key in ("provenance", "stale_entries"):
        if d.get(key) is not None:
            out[key] = d[key]
    out.update(timing_metrics(keep, period_ps))
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--coremark")
    ap.add_argument("--coremark-llm")
    ap.add_argument("--coremark-pro")
    ap.add_argument("--coremark-pro-label")
    ap.add_argument("--timing")
    ap.add_argument("--rev")
    args = ap.parse_args()
    if not args.coremark and not args.coremark_llm and not args.coremark_pro and not args.timing:
        print("nothing to update (need --coremark, --coremark-llm, --coremark-pro and/or --timing)",
              file=sys.stderr)
        return 2

    try:
        data = _load(OUT)
    except (OSError, ValueError):
        data = {}
    try:
        if args.coremark:
            data["coremark"] = coremark_block(args.coremark, args.rev)
        if args.coremark_llm:
            data["coremark_llm"] = coremark_block(args.coremark_llm, args.rev)
        if args.coremark_pro:
            data["coremark_pro"] = coremark_pro_block(
                args.coremark_pro, args.rev, args.coremark_pro_label)
        if args.timing:
            data["timing"] = timing_block(args.timing, args.rev)
    except (OSError, ValueError, KeyError) as exc:
        print(f"update_public_status: {exc}", file=sys.stderr)
        return 1

    data["updated_at"] = _now()
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    tmp = OUT + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2, ensure_ascii=False, sort_keys=True)
        fh.write("\n")
    os.replace(tmp, OUT)
    print(f"updated {os.path.relpath(OUT, ROOT)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
