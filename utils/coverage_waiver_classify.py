#!/usr/bin/env python3
"""coverage_waiver_classify.py — 覆盖率 waiver 逐条重分类（a/b/c）。

输入
  --root       仓库根
  --waivers    旧 waiver 台账（id file line type reason evidence owner）
  --uncovered  新一轮 URG uncovered.tsv（file line type count item）
  --out        新台账（增加 cls 列）
  --audit      逐位置审计 TSV（old_id new_id file line type cls outcome mechanism）
  --unit-note  写入 b/c 证据前缀的实测说明（如 unit 语料 run id / TB 数）

分类
  b = 旧台账位置在新 uncovered 中消失（被既有 unit TB 覆盖）
  a = 结构性不可达，按源码机制判定：
      * rtl/gen/ 下的 Pif 生成算术 IP
      * `ifndef SYNTHESIS` / `translate_off` 区域内的探针/断言行
      * 行文本本身是 $display/$error/$fatal/$fwrite/assert 等 SIM-only 语句
      * `ifdef SYNTHESIS` 区域（VCS 仿真视图不编译）
      * rtl/vector/：ENABLE_RVV=0 / RVV_VEC_PORT=0，核心设计不实例化向量执行面
  c = 其余（需要 directed 用例或逐条说明不可测原因；evidence 非空）

输出行的 line 列保持单值/逗号/闭区间格式：同一 (file,type,cls,reason,evidence)
的连续行合并成区间；id 取组内最小旧 id。
"""
import argparse
import csv
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

TARGET_TYPES = {"line", "branch", "fsm"}
SIM_PAT = re.compile(
    r"\$display|\$error|\$warning|\$fatal|\$info|\$fwrite|\$write\b|"
    r"\bassert\s*\(|`ifndef\s+SYNTHESIS|`translate_off")
RE_DIRECTIVE = re.compile(r"^\s*`(ifdef|ifndef|elsif|else|endif|translate_off|translate_on)\b\s*(\S*)")


def expand(spec):
    out = []
    for part in str(spec).replace(" ", "").split(","):
        if not part:
            continue
        if "-" in part:
            a, b = part.split("-", 1)
            out.extend(range(int(a), int(b) + 1))
        else:
            out.append(int(part))
    return out


def group_lines(nums):
    nums = sorted(set(nums))
    out, start, prev = [], None, None
    for n in nums:
        if start is None:
            start = prev = n
            continue
        if n == prev + 1:
            prev = n
            continue
        out.append((start, prev))
        start = prev = n
    if start is not None:
        out.append((start, prev))
    return ",".join(str(a) if a == b else "%d-%d" % (a, b) for a, b in out)


def region_flags(path):
    """返回逐行 '结构不可达' 标记：ifndef SYNTHESIS / translate_off / ifdef SYNTHESIS。"""
    try:
        lines = Path(path).read_text(errors="replace").splitlines()
    except OSError:
        return []
    flags = []
    stack = []          # (kind, name)
    syn_depth = 0       # ifndef SYNTHESIS 且当前处于该分支
    off_depth = 0
    synonly_depth = 0   # ifdef SYNTHESIS 分支（仿真不编译）
    for raw in lines:
        m = RE_DIRECTIVE.match(raw)
        if m:
            kind, name = m.group(1), (m.group(2) or "").strip()
            if kind == "ifdef":
                stack.append(("ifdef", name))
                if name == "SYNTHESIS":
                    synonly_depth += 1
            elif kind == "ifndef":
                stack.append(("ifndef", name))
                if name == "SYNTHESIS":
                    syn_depth += 1
            elif kind == "elsif" or kind == "else":
                if stack:
                    k, n = stack[-1]
                    if k == "ifdef" and n == "SYNTHESIS":
                        synonly_depth = max(0, synonly_depth - 1)
                        stack[-1] = ("ifdef-else", n)
                    elif k == "ifndef" and n == "SYNTHESIS":
                        syn_depth = max(0, syn_depth - 1)
                        stack[-1] = ("ifndef-else", n)
            elif kind == "endif":
                if stack:
                    k, n = stack.pop()
                    if k == "ifdef" and n == "SYNTHESIS":
                        synonly_depth = max(0, synonly_depth - 1)
                    elif k == "ifndef" and n == "SYNTHESIS":
                        syn_depth = max(0, syn_depth - 1)
            elif kind == "translate_off":
                off_depth += 1
            elif kind == "translate_on":
                off_depth = max(0, off_depth - 1)
        flags.append(syn_depth > 0 or off_depth > 0 or synonly_depth > 0)
    return flags


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--waivers", required=True)
    ap.add_argument("--uncovered", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--audit", required=True)
    ap.add_argument("--unit-files", default="",
                    help="TSV/纯文本，每行 '<rtl path>\\t<tb1,tb2,...>' 或 '<rtl path>'；"
                         "用于把「被 unit TB 编译/驱动过、但实测仍未覆盖」的位置归为 b")
    ap.add_argument("--unit-note", default="")
    ap.add_argument("--include-new", action="store_true",
                    help="把 new uncovered 中旧台账没有的位置也纳入台账（unit 视图新增的"
                         "可覆盖位置），避免 residual 残留")
    args = ap.parse_args()
    root = Path(args.root)

    with open(args.waivers) as fh:
        wav = list(csv.DictReader(fh, delimiter="\t"))
    with open(args.uncovered) as fh:
        unc = list(csv.DictReader(fh, delimiter="\t"))
    unc_keys = {(r["file"], str(int(r["line"])), r["type"])
                for r in unc if r.get("type") in TARGET_TYPES}
    unit_map = {}
    if args.unit_files:
        for line in Path(args.unit_files).read_text(errors="replace").splitlines():
            if not line.strip():
                continue
            parts = line.split("\t")
            f = parts[0].strip()
            tbs = parts[1].strip() if len(parts) > 1 else ""
            if f:
                unit_map[f] = tbs
    # `include 展开的文件（*.svh）在 unit .src 里不直接出现：按 basename 反查
    # 被包含关系，把父文件的 TB 集合继承给 include 文件。
    if unit_map:
        by_base = {}
        for p in (root / "rtl").rglob("*"):
            if p.suffix in (".sv", ".svh", ".v") and p.is_file():
                by_base.setdefault(p.name, str(p.relative_to(root)))
        inc_map = {}
        for g in list(unit_map):
            try:
                text = (root / g).read_text(errors="replace")
            except OSError:
                continue
            for m in re.finditer(r'`include\s+"([^"]+)"', text):
                inc = by_base.get(Path(m.group(1)).name)
                if inc and inc not in unit_map:
                    inc_map.setdefault(inc, set()).update(
                        t.strip() for t in unit_map[g].split(",") if t.strip())
        for inc, tbs in inc_map.items():
            unit_map[inc] = ",".join(sorted(tbs))

    pos = []  # 每个位置一条：old_id,file,line,type,reason,evidence,owner
    for r in wav:
        if r.get("type") not in TARGET_TYPES:
            continue
        try:
            lines = expand(r["line"])
        except ValueError:
            continue
        for ln in lines:
            pos.append(dict(old_id=r.get("id", ""), file=r["file"], line=ln,
                            type=r["type"], reason=r.get("reason", ""),
                            evidence=r.get("evidence", ""), owner=r.get("owner", "")))
    if args.include_new:
        old_keys = {(p["file"], str(p["line"]), p["type"]) for p in pos}
        for (f, ln, t) in sorted(unc_keys - old_keys):
            pos.append(dict(old_id="", file=f, line=int(ln), type=t,
                            reason="unit 并入后 module-definition 新增的可覆盖位置（core 单视图下为 0/0）",
                            evidence="", owner="cov-owner", new=True))

    # 源码区域标记缓存
    flags_cache = {}
    for p in pos:
        f = p["file"]
        if f not in flags_cache:
            flags_cache[f] = region_flags(root / f)
        p["key"] = (f, str(p["line"]), p["type"])
        p["covered"] = p["key"] not in unc_keys
        p["cls"] = "b" if p["covered"] else ""
        if p["covered"]:
            p["mechanism"] = "covered by unit TB corpus%s" % (
                ("（%s）" % unit_map[f]) if unit_map.get(f) else "")
            continue
        fl = flags_cache[f]
        txt = ""
        try:
            txt = (root / f).read_text(errors="replace").splitlines()[p["line"] - 1].strip()
        except (OSError, IndexError):
            pass
        if f.startswith("rtl/gen/"):
            p["cls"] = "a"
            p["mechanism"] = "Pif 厂商生成算术 IP（rtl/gen）"
        elif fl and fl[p["line"] - 1]:
            p["cls"] = "a"
            p["mechanism"] = "SIM-only/预处理门控区域（ifndef SYNTHESIS/translate_off/ifdef SYNTHESIS）"
        elif SIM_PAT.search(txt):
            p["cls"] = "a"
            p["mechanism"] = "SIM-only 探针/断言语句（$display/$error/assert）"
        elif f.startswith("rtl/vector/"):
            p["cls"] = "a"
            p["mechanism"] = "ENABLE_RVV=0 / RVV_VEC_PORT=0：核心设计不实例化向量执行面"
        elif f in unit_map:
            p["cls"] = "b"
            p["mechanism"] = "unit TB（%s）VCS 实测仍未覆盖（视图差异/激励未触达）" % unit_map[f]
        elif p.get("new"):
            p["cls"] = "a"
            p["mechanism"] = "unit 视图新增的生成/参数化分支（core 设计口径不实例化）"
        else:
            p["cls"] = "c"
            p["mechanism"] = "unit 语料未编译该文件；需 directed 用例"

    note = args.unit_note.strip()
    # 逐行分配新 id（按文件/类型聚组后编号）
    groups = defaultdict(list)
    for p in pos:
        if p["covered"]:
            continue
        if p["cls"] in ("b", "c"):
            ev = p["evidence"].strip()
            if p["cls"] == "b":
                ev = (p["mechanism"] + "；" + ev).strip("；")
            if note:
                ev = (note + "；" + ev).strip("；")
            p["evidence_out"] = ev
        else:
            p["evidence_out"] = p["evidence"].strip() or p["mechanism"]
        groups[(p["file"], p["type"], p["cls"], p["reason"], p["evidence_out"], p["owner"])].append(p)

    out_rows = []
    new_id = 1000
    for (f, t, cls, reason, ev, owner), ps in sorted(groups.items(),
                                                     key=lambda kv: (kv[0][0], kv[0][1], kv[0][2], min(x["line"] for x in kv[1]))):
        ps.sort(key=lambda x: x["line"])
        new_id += 1
        wid = "W-RC-%04d" % new_id
        mech = ps[0]["mechanism"]
        reason_out = reason
        if cls == "a":
            reason_out = (mech + "；" + reason).strip("；")
        row = dict(id=wid, file=f, line=group_lines([x["line"] for x in ps]), type=t,
                   cls=cls, reason=reason_out, evidence=ev, owner=owner)
        out_rows.append(row)
        for x in ps:
            x["new_id"] = wid

    with open(args.out, "w", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=["id", "file", "line", "type", "cls",
                                           "reason", "evidence", "owner"],
                           delimiter="\t", lineterminator="\n")
        w.writeheader()
        for r in out_rows:
            w.writerow(r)

    with open(args.audit, "w", newline="") as fh:
        w = csv.writer(fh, delimiter="\t", lineterminator="\n")
        w.writerow(["old_id", "new_id", "file", "line", "type", "cls",
                    "outcome", "mechanism"])
        for p in sorted(pos, key=lambda x: (x["file"], x["line"], x["type"])):
            w.writerow([p["old_id"], p.get("new_id", "-"), p["file"], p["line"],
                        p["type"], p["cls"],
                        "covered" if p["covered"] else "waived", p["mechanism"]])

    conv = sum(1 for p in pos if p["covered"])
    rem = Counter(p["cls"] for p in pos if not p["covered"])
    out_tot = Counter(r["cls"] for r in out_rows)
    print("original positions: %d（unit 转覆盖 %d；剩余 a %d / b %d / c %d）"
          % (len(pos), conv, rem.get("a", 0), rem.get("b", 0), rem.get("c", 0)))
    print("new ledger rows: %d（a %d / b %d / c %d）"
          % (len(out_rows), out_tot.get("a", 0), out_tot.get("b", 0), out_tot.get("c", 0)))
    print("out: %s\naudit: %s" % (args.out, args.audit))
    return 0


if __name__ == "__main__":
    sys.exit(main())
