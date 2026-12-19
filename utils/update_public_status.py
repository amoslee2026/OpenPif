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


def timing_block(path: str, rev: str | None) -> dict:
    d = _load(path)
    blocks = d.get("blocks")
    if not isinstance(blocks, list):
        raise ValueError(f"{path}: missing blocks[]")
    keep = []
    for b in blocks:
        if not isinstance(b, dict):
            continue
        keep.append({
            "block": str(b.get("block", "?")),
            "valid": bool(b.get("valid", True)),
            "wns_ps": None if b.get("wns_ps") is None else float(b["wns_ps"]),
            "levels": b.get("levels"),
            "area_um2": b.get("area_um2"),
            "top_path": b.get("top_path"),
            "reason": b.get("reason"),
        })
    return {
        "period_ps": float(d.get("period_ps", 400)),
        "required_ps": float(d.get("required_ps", 328.5)),
        "generated_at": d.get("generated_at", _now()),
        "blocks": keep,
        "source": os.path.relpath(path, ROOT),
        "source_sha256": _sha256(path),
        "rev": rev,
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--coremark")
    ap.add_argument("--coremark-llm")
    ap.add_argument("--timing")
    ap.add_argument("--rev")
    args = ap.parse_args()
    if not args.coremark and not args.coremark_llm and not args.timing:
        print("nothing to update (need --coremark, --coremark-llm and/or --timing)",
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
