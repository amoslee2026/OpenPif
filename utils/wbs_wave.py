#!/usr/bin/env python3
"""波次执行的「算 + 拼任务书」部分（eval 侧负责 `agent()` + `wait()` 派发与屏障）。

用法（两步，边界固定）：
  1. 本脚本：`uv run --no-project python utils/wbs_wave.py --cap 6 --out plan/ongoing/graph/wave.json`
     → 生成 `{batch:[{id,owner,prompt}...], skipped:[...]}`；纯读图，不派发、不写台账。
  2. eval（Python 内核）：
     ```python
     import json; wave = json.load(open("plan/ongoing/graph/wave.json"))
     hs = [agent(item["prompt"], label=item["id"]) for item in wave["batch"]]   # 不 await 才是 handle
     res = await wait(hs)            # 波次屏障（DAG 波，见 xd://eval/agents）
     ```
     注意：Python 里 `await agent(...)` 返回的是**最终文本**，不是 handle；要 handle 就别 await。
     回包后由主 session 按 §9.6 apply 规则落台账（单写者）。

任务书模板（每条 prompt 由本脚本拼好）：
  # Target / # Change / # Acceptance / 文件域 / 回包契约四字段。
退出码：0 = 已写出；2 = 图文件缺失。
"""

from __future__ import annotations

import argparse
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
NODES = ROOT / "plan" / "ongoing" / "graph" / "nodes.tsv"
READY = ROOT / "utils" / "wbs_ready.py"

PROMPT = """# Target
任务卡 `{id}`：{title}
- 文件域（只准改这些）：{domains}
- 判据（可能为散文，不可直接执行）：{gate}
- 任务书出处：`plan/ongoing/wbs.md` 中 `{id}` 行（含完整判据与交付物）
- owner：{owner}

# Change
1. 先确认判据的可执行命令（若上面是散文，去 `plan/ongoing/wbs.md` 的 `{id}` 行、或用例目录找真实命令）；找不到就先回包 `blocked` 并写明缺什么，不要自造命令。
2. 在文件域内做最小修复/实现，保持既有契约（签名/端口/参数）不变。
3. 改完在本树重跑该命令；绿了再回包。

# Acceptance
gate 命令退出码 0 且输出可复现；`git diff --name-only` ⊆ 文件域；不回退他人改动。

# 回包契约（硬）
最后一行四个 TAB 分隔字段：`{id}#1<TAB>state<TAB>evidence-path<TAB>gate 结论`。
"""


def load_ready(cap: int) -> dict:
    import subprocess

    out = subprocess.run(
        [sys.executable, str(READY), "--cap", str(cap), "--json"],
        capture_output=True, text=True, cwd=ROOT,
    )
    if out.returncode != 0:
        raise SystemExit(f"[wbs_wave] wbs_ready 失败: {out.stderr.strip()}")
    return json.loads(out.stdout)


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="生成波次任务书（不派发）")
    ap.add_argument("--cap", type=int, default=6)
    ap.add_argument("--out", default=str(ROOT / "plan" / "ongoing" / "graph" / "wave.json"))
    args = ap.parse_args(argv)

    data = load_ready(max(1, args.cap))
    batch = []
    for t in data["batch"]:
        batch.append({**t, "prompt": PROMPT.format(
            id=t["id"], title=t["title"] or "-",
            domains=";".join(t["domains"]) or "-", gate=t["gate"] or "-", owner=t["owner"] or "-")})
    wave = {"batch": batch, "skipped": data["skipped"]}
    out = pathlib.Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(wave, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"[wbs_wave] {out.relative_to(ROOT)}: batch={len(batch)} skipped={len(wave['skipped'])}")
    for t in batch:
        print(f"  - {t['id']} owner={t['owner']} domains={';'.join(t['domains']) or '-'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
