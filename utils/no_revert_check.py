#!/usr/bin/env python3
"""no_revert_check.py — ST12 禁退清单机检（只读，不改仓）。

@spec-ref: docs/wbs-flow-graph.md#0.2 ST12

清单：`plan/ongoing/no_revert.tsv`（TAB 分隔、`#` 注释、表头 5 列
`id kind target why allow_by`）。命中即「非用户许可禁止回退」，需用户批准（X-NN）
并在清单追加一行留痕。

五类判据（kind 列）：
  file   : `git diff --diff-filter=D --no-renames --name-only <base>..<head>` 命中的
           路径以 target 为前缀（目录型 target 以 `/` 结尾）即违规。
           `--no-renames` 让 `git mv` 移出受保护目录也表现为「删除」，不可绕过。
  enable : `git diff -U0 <base>..<head> -- rtl` 中被删除的行（`^-` 且非 `---`）
           匹配 target（ERE）即违规——enable 被删或被改值都会先删掉旧行。
  target : target 形如 `<key> <num>`。当前值查找顺序：
           1) `plan/ongoing/goal.tsv` 的 check_cmd 列，正则
              `goal_probe\\.py\\s+<key>\\s+([0-9.]+)`；
           2) `plan/goal.md`：`<key>` 之后 40 字符内的 `≤|≥|=|<|>` + 数字；
           3) 两处都查不到 ⇒ 判违规 `target-missing`（静默删目标值 = 降档，ST12）。
           方向表：coremark=up（新值更小即违规）、f2id=down（新值更大即违规），
           未知 key 默认 up。
  rtl    : target 形如 `<path>:<ERE>`。`git diff -U0 <base>..<head> -- <path>` 中被
           删除的行命中 ERE 即违规（文件整体删除亦违规）——用于登记「组合约束」
           落在具体 RTL 行上的禁退项。
  commit : `git log --format='%H %s' <base>..<head>` 中 subject 含
           `This reverts commit` 的 commit，`git show --name-only --format=` 命中
           target（ERE 路径）即违规。

输出：每条 `NR-xx kind=<k> target=<t> :: <evidence>`，末行 `violations=N rc=1`。
退出码：0 = 无违规；1 = 有违规；2 = 用法/仓库错误（含清单格式错、正则错、base 解析失败）。
`--json` 输出 `{base, head, violations:[{id,kind,target,evidence}], rc}`。

用法：
  uv run --no-project python utils/no_revert_check.py [--base REV] [--head REV]
                                                      [--json] [--list PATH]

base 缺省：`git describe --tags --abbrev=0 --match '*-pass'` 成功则用之，否则
`HEAD~50`；两者都拿不到 ⇒ rc=2 并提示显式 `--base`（不静默放行）。
`base` 与 `head` 指向同一 commit（如 `--base HEAD`）⇒ 空 diff，直接 rc=0。
"""

import argparse
import json
import os
import re
import subprocess
import sys

DEFAULT_LIST = "plan/ongoing/no_revert.tsv"
GOAL_TSV = "plan/ongoing/goal.tsv"
GOAL_MD = "plan/goal.md"
TARGET_DIRECTION = {"coremark": "up", "f2id": "down"}
NUM_RE = r"[0-9]+(?:\.[0-9]+)?"


class CheckError(Exception):
    """用法/仓库错误：rc=2。"""


def git(args, cwd):
    proc = subprocess.Popen(
        ["git"] + args,
        cwd=cwd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        universal_newlines=True,
    )
    out, err = proc.communicate()
    return proc.returncode, out, err


def repo_root(start):
    rc, out, err = git(["rev-parse", "--show-toplevel"], start)
    if rc != 0:
        raise CheckError(f"不在 git 仓库内：{err.strip() or start}")
    return out.strip()


def resolve_rev(root, rev):
    rc, out, _ = git(["rev-parse", "--verify", "--quiet", rev + "^{commit}"], root)
    if rc != 0:
        raise CheckError(f"无法解析 revision: {rev}（try: git rev-parse {rev}）")
    return out.strip()


def resolve_base(root, explicit):
    if explicit:
        return explicit
    rc, out, _ = git(["describe", "--tags", "--abbrev=0", "--match", "*-pass"], root)
    if rc == 0 and out.strip():
        return out.strip()
    rc, _, _ = git(["rev-parse", "--verify", "--quiet", "HEAD~50^{commit}"], root)
    if rc == 0:
        return "HEAD~50"
    raise CheckError(
        "无法确定 --base：没有 *-pass tag，且 HEAD~50 不存在（仓库历史过短）；"
        "请显式 --base REV（如 --base <tag>）"
    )


def load_list(path):
    if not os.path.isfile(path):
        raise CheckError(f"清单不存在：{path}")
    rows = []
    with open(path, "r") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            cols = line.split("\t")
            if cols[0] == "id":
                continue
            if len(cols) < 3:
                raise CheckError(f"{path}:{lineno} 列数不足 3（需要 id kind target）：{line!r}")
            ident, kind, target = cols[0], cols[1], cols[2]
            if kind not in ("file", "enable", "target", "commit", "rtl"):
                raise CheckError(
                    f"{path}:{lineno} 未知 kind={kind!r}（file|enable|target|commit|rtl）"
                )
            row = {"id": ident, "kind": kind, "target": target, "line": lineno}
            if kind == "rtl":
                if ":" not in target:
                    raise CheckError(
                        f"{path}:{lineno} rtl 类 target 需形如 <path>:<ERE>：{target!r}"
                    )
                rtl_path, rtl_rx = target.split(":", 1)
                try:
                    row["path"] = rtl_path
                    row["rx"] = re.compile(rtl_rx)
                except re.error as exc:
                    raise CheckError(f"{path}:{lineno} 正则非法（{exc}）：{rtl_rx!r}")
            if kind in ("enable", "commit"):
                try:
                    row["rx"] = re.compile(target)
                except re.error as exc:
                    raise CheckError(f"{path}:{lineno} 正则非法（{exc}）：{target!r}")
            rows.append(row)
    if not rows:
        raise CheckError(f"清单为空（无数据行）：{path}")
    return rows


def deleted_paths(root, base, head):
    rc, out, err = git(
        ["diff", "--diff-filter=D", "--no-renames", "--name-only", base + ".." + head], root
    )
    if rc != 0:
        raise CheckError(f"git diff 失败：{err.strip()}")
    return [p for p in out.splitlines() if p.strip()]


def deleted_rtl_lines(root, base, head):
    """返回 [(path, text)]：rtl/** 中被删除的行。"""
    rc, out, err = git(["diff", "-U0", base + ".." + head, "--", "rtl"], root)
    if rc != 0:
        raise CheckError(f"git diff rtl 失败：{err.strip()}")
    result = []
    cur = None
    for line in out.splitlines():
        if line.startswith("diff --git "):
            m = re.match(r"^diff --git a/(.+) b/(.+)$", line)
            cur = m.group(2) if m else None
            continue
        if line.startswith("--- "):
            if line.startswith("--- a/"):
                cur = line[6:]
            continue
        if line.startswith("+++ "):
            if line.startswith("+++ b/"):
                cur = line[6:]
            continue
        if line.startswith("-") and not line.startswith("---"):
            result.append((cur, line[1:]))
    return result


def find_current_target(root, key):
    """按 goal.tsv → plan/goal.md 顺序找当前目标值；查不到返回 None。"""
    path = os.path.join(root, GOAL_TSV)
    num_rx = re.compile(r"goal_probe\.py\s+" + re.escape(key) + r"\s+(" + NUM_RE + r")")
    if os.path.isfile(path):
        with open(path, "r") as fh:
            for line in fh:
                if line.lstrip().startswith("#"):
                    continue
                cols = line.rstrip("\n").split("\t")
                hay = cols[3] if len(cols) > 3 else line
                m = num_rx.search(hay)
                if m:
                    return float(m.group(1)), f"{GOAL_TSV} check_cmd"

    path = os.path.join(root, GOAL_MD)
    if os.path.isfile(path):
        with open(path, "r") as fh:
            text = fh.read()
        val_rx = re.compile(r"(?:≤|≥|=|<|>)\s*(" + NUM_RE + r")")
        idx = 0
        while True:
            idx = text.find(key, idx)
            if idx < 0:
                break
            window = text[idx + len(key): idx + len(key) + 40]
            m = val_rx.search(window)
            if m:
                return float(m.group(1)), f"{GOAL_MD}（{key} 后 40 字符）"
            idx += len(key)
    return None


def fmt_num(v):
    return f"{v:g}" if v != int(v) else f"{int(v):d}"


def check_targets(root, rows, violations):
    for row in rows:
        parts = row["target"].split()
        if len(parts) != 2:
            raise CheckError(
                f"no_revert.tsv:{row['line']} target 需为 `<key> <num>`：{row['target']!r}"
            )
        key, declared_s = parts
        try:
            declared = float(declared_s)
        except ValueError:
            raise CheckError(f"no_revert.tsv:{row['line']} target 数值非法：{row['target']!r}")
        found = find_current_target(root, key)
        if found is None:
            violations.append(
                {
                    "id": row["id"],
                    "kind": row["kind"],
                    "target": row["target"],
                    "evidence": f"target-missing: {key} 未在台账/goal.md 中找到",
                }
            )
            continue
        current, where = found
        direction = TARGET_DIRECTION.get(key, "up")
        if direction == "up" and current < declared:
            violations.append(
                {
                    "id": row["id"],
                    "kind": row["kind"],
                    "target": row["target"],
                    "evidence": (
                        f"target-lower: {key} 当前 {fmt_num(current)} < 声明 "
                        f"{fmt_num(declared)}（读自 {where}）"
                    ),
                }
            )
        elif direction == "down" and current > declared:
            violations.append(
                {
                    "id": row["id"],
                    "kind": row["kind"],
                    "target": row["target"],
                    "evidence": (
                        f"target-raised: {key} 当前 {fmt_num(current)} > 声明 "
                        f"{fmt_num(declared)}（读自 {where}）"
                    ),
                }
            )


def check_file(root, base, head, rows, violations):
    dels = None
    for row in rows:
        if dels is None:
            dels = deleted_paths(root, base, head)
        target = row["target"]
        for path in dels:
            if target.endswith("/"):
                hit = path.startswith(target)
            else:
                hit = path == target or path.startswith(target + "/")
            if hit:
                violations.append(
                    {
                        "id": row["id"],
                        "kind": row["kind"],
                        "target": target,
                        "evidence": f"deleted: {path}（{base}..{head}）",
                    }
                )


def check_enable(root, base, head, rows, violations):
    lines = None
    for row in rows:
        if lines is None:
            lines = deleted_rtl_lines(root, base, head)
        rx = row["rx"]
        for path, text in lines:
            if rx.search(text):
                violations.append(
                    {
                        "id": row["id"],
                        "kind": row["kind"],
                        "target": row["target"],
                        "evidence": f"deleted_line: {path or '?'}: {text.strip()}",
                    }
                )


def check_rtl(root, base, head, rows, violations):
    """rtl 类：target 形如 `<path>:<ERE>`；该文件中被删除的行命中 ERE 即违规。

    用于登记「组合约束」所在的具体 RTL 行（比 enable 的整目录扫描更精确）：
    删掉/改掉该行即视为回退；文件整体删除同样违规。
    """
    cache = {}
    for row in rows:
        path = row["path"]
        rx = row["rx"]
        if path not in cache:
            rc, out, err = git(["diff", "-U0", base + ".." + head, "--", path], root)
            if rc != 0:
                raise CheckError(f"git diff {path} 失败：{err.strip()}")
            cache[path] = out
        out = cache[path]
        if not out.strip():
            continue
        if "deleted file mode" in out:
            violations.append(
                {
                    "id": row["id"],
                    "kind": row["kind"],
                    "target": row["target"],
                    "evidence": f"deleted: {path}（{base}..{head}）",
                }
            )
            continue
        for line in out.splitlines():
            if line.startswith("-") and not line.startswith("---") and rx.search(line[1:]):
                violations.append(
                    {
                        "id": row["id"],
                        "kind": row["kind"],
                        "target": row["target"],
                        "evidence": f"deleted_line: {path}: {line[1:].strip()}",
                    }
                )
                break


def check_commit(root, base, head, rows, violations):
    rc, out, err = git(["log", "--format=%H %s", base + ".." + head], root)
    if rc != 0:
        raise CheckError(f"git log 失败：{err.strip()}")
    reverts = []
    for line in out.splitlines():
        sha, _, subject = line.partition(" ")
        if "This reverts commit" in subject:
            reverts.append((sha, subject))
    for row in rows:
        rx = row["rx"]
        for sha, subject in reverts:
            rc, names, err = git(["show", "--name-only", "--format=", sha], root)
            if rc != 0:
                raise CheckError(f"git show {sha} 失败：{err.strip()}")
            for path in names.splitlines():
                if path.strip() and rx.search(path):
                    violations.append(
                        {
                            "id": row["id"],
                            "kind": row["kind"],
                            "target": row["target"],
                            "evidence": f"revert_commit: {sha[:12]} {subject} :: {path}",
                        }
                    )
                    break


def parse_args(argv):
    p = argparse.ArgumentParser(
        description="ST12 禁退清单机检（只读）。判据见 docs/wbs-flow-graph.md §0.2 ST12。",
        epilog=(
            "判据：file=删除路径命中 target 前缀；enable=rtl 中被删行匹配 target 正则；"
            "target=coremark 变小 / f2id 变大 / 查不到目标值；"
            "commit=subject 含 'This reverts commit' 且改动命中 target 路径正则。\n"
            "输出：每条 `NR-xx kind=<k> target=<t> :: <evidence>`，末行 `violations=N rc=1`；"
            "--json 输出 {base, head, violations, rc}。\n"
            "退出码：0=无违规 / 1=有违规 / 2=用法或仓库错误"
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument("--base", help="比较起点（缺省：最近的 *-pass tag，否则 HEAD~50）")
    p.add_argument("--head", default="HEAD", help="比较终点（缺省 HEAD）")
    p.add_argument("--json", action="store_true", help="输出 JSON")
    p.add_argument("--list", default=DEFAULT_LIST, help=f"清单路径（缺省 {DEFAULT_LIST}）")
    return p.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    root = repo_root(os.getcwd())
    base = resolve_base(root, args.base)
    base_sha = resolve_rev(root, base)
    head_sha = resolve_rev(root, args.head)
    list_path = args.list if os.path.isabs(args.list) else os.path.join(root, args.list)
    rows = load_list(list_path)

    violations = []
    if base_sha != head_sha:
        for kind in ("file", "enable", "commit", "rtl"):
            subset = [r for r in rows if r["kind"] == kind]
            if not subset:
                continue
            if kind == "file":
                check_file(root, base_sha, head_sha, subset, violations)
            elif kind == "enable":
                check_enable(root, base_sha, head_sha, subset, violations)
            elif kind == "rtl":
                check_rtl(root, base_sha, head_sha, subset, violations)
            else:
                check_commit(root, base_sha, head_sha, subset, violations)
        check_targets(root, [r for r in rows if r["kind"] == "target"], violations)

    order = {r["id"]: i for i, r in enumerate(rows)}
    violations.sort(key=lambda v: order.get(v["id"], 1 << 30))
    rc = 1 if violations else 0

    if args.json:
        print(
            json.dumps(
                {
                    "base": base,
                    "head": args.head,
                    "violations": [
                        {k: v[k] for k in ("id", "kind", "target", "evidence")} for v in violations
                    ],
                    "rc": rc,
                },
                ensure_ascii=False,
                indent=2,
                sort_keys=True,
            )
        )
    else:
        for v in violations:
            print(f"{v['id']} kind={v['kind']} target={v['target']} :: {v['evidence']}")
        print(f"violations={len(violations)} rc={rc}")
    return rc


if __name__ == "__main__":
    try:
        sys.exit(main())
    except CheckError as exc:
        sys.stderr.write(f"no_revert_check: {exc}\n")
        sys.exit(2)
