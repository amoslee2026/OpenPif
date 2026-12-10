#!/usr/bin/env python3
"""isa_cov.py — 337 条 ISA 矩阵的动态覆盖率台账（参考 TB 全量例 / ext 用例）

做什么
  1) 从 spec/design/iss_matrix_isa.md 的 §1/§2 提取规范指令清单（去重后应为 337 条；
     §3 的说明性反引号行不算指令）。
  2) 对每个用例：用 objdump -d -M no-aliases 建 PC→助记符表，再读 TB 的 `+trace`
     产物（每行 `<pc> <inst> <wdata>`）做**动态**覆盖率统计——只算真正退休过的指令，
     不把"ELF 里存在但没执行"的代码算进去。
  3) 输出 JSON（机读）+ Markdown（人读）；`diff` 子命令给 before/after 增量。

用法
  python3 utils/isa_cov.py build \
      --matrix spec/design/iss_matrix_isa.md \
      --objdump <厂商 A>/bin/riscv64-unknown-elf-objdump \
      --elf-dir logs/vendor_tb/build \
      --trace-dir temp/vext/cov19 \
      --cases "max_power_novec,hello_world,..." \
      --title "baseline: 参考 TB 全量例" --out temp/vext/cov19.json --md reports/verification/isa_cov_baseline.md

  python3 utils/isa_cov.py diff --before temp/vext/cov19.json --after temp/vext/cov_after.json \
      --md reports/verification/isa_cov_delta.md

口径与限制（写进报告）
  · trace 是退休观测（retire_pc64/inst），所以中断/异常路径只统计实际退休的指令。
  · 助记符归一化：objdump `-M no-aliases` + `th.` 前缀剥离；RVV 的矩阵行是**族**粒度
    （vset 族、vle*/vse*、整数算术族……），族代表指令命中即记该族覆盖（报告里注明）。
  · 一个 mnemonic 命中多个族时取第一个匹配（order 见 rvv_family）。
"""

import argparse
import collections
import json
import os
import re
import subprocess
import sys

# ---------------------------------------------------------------- matrix ----
def parse_matrix(path):
    rows = []
    seen = set()
    in_sec = False
    with open(path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("## 1 "):
                in_sec = True
                continue
            if line.startswith("## 3"):
                in_sec = False
                continue
            if not in_sec or not line.startswith("|"):
                continue
            cells = [c.strip() for c in line.strip().strip("|").split("|")]
            if not cells:
                continue
            m = cells[0]
            if not (m.startswith("`") and m.endswith("`")):
                continue
            name = m.strip("`")
            if "`" in name:          # 反引号拼接的说明行，不是单条指令
                continue
            if name in seen:         # MULHS 在两张表里各出现一次
                continue
            seen.add(name)
            rows.append({"name": name, "ext": cells[1] if len(cells) > 1 else ""})
    return rows


# ------------------------------------------------------------ mnemonic ------
ALIASES = {
    "sext.w": "addiw", "zext.w": "add.uw", "not": "xori", "neg": "sub",
    "negw": "subw", "mv": "add", "li": "addi", "seqz": "sltiu", "snez": "sltu",
    "sltz": "slt", "sgtz": "slt", "beqz": "beq", "bnez": "bne", "blez": "bge",
    "bgez": "bge", "bltz": "blt", "bgtz": "blt", "j": "jal", "jr": "jalr",
    "ret": "jalr", "call": "jal", "tail": "jal", "nop": "addi",
    # 手册笔误：矩阵的 MULHS 即 RISC-V 的 MULHSU（spec/design/iss_matrix.md 第 7 条）
    "mulhsu": "mulhs",
    # RVC 伪指令在 no-aliases 下仍可能出现的写法
    "c.nop": "c.nop", "c.jr": "c.jr", "c.jalr": "c.jalr",
}


def norm(m):
    m = m.strip().lower()
    if m.startswith("th."):
        m = m[3:]
    # aq/rl 是顺序标注，不是不同指令；矩阵每操作一行（W0 单核忽略）
    for suf in (".aqrl", ".aq", ".rl"):
        if m.endswith(suf):
            m = m[:-len(suf)]
            break
    m = ALIASES.get(m, m)
    return m.upper()


def row_lookup(names):
    """names: matrix name -> index；同时给出族关键词索引。"""
    by_up = {n.upper(): i for i, n in enumerate(names)}
    fam = {}

    def find(key):
        for i, n in enumerate(names):
            if key in n.upper():
                fam[key] = i
                return i
        return None

    fam["vset"] = find("VSETVLI/VSETVL/VSETIVLI")
    fam["vle"] = find("VLE*/VSE*")
    fam["vint"] = find("VADD/VSUB")
    fam["vsat"] = find("VSADD/VSSUB")
    fam["vfloat"] = find("VFADD/VFSUB")
    fam["vcmp"] = find("VMSEQ/VMSLT")
    fam["vmv"] = find("VMV.X.S/VMV.S.X")
    fam["vslide"] = find("VSLIDEUP")
    fam["vred"] = find("VREDSUM")
    fam["vamo"] = find("VAMOSWAP/VAMOADD")
    fam["vmask"] = find("VLM.V/VSM.V")
    fam["vmaskbit"] = find("VCPOP.M/VFIRST.M")
    fam["vwiden"] = find("VWADD/VNSRL")
    fam["vbf16"] = find("VFWNMUL/VFWMACCBF16")
    return by_up, fam


def rvv_family(m, fam):
    if m in ("VSETVLI", "VSETVL", "VSETIVLI"):
        return fam.get("vset")
    if m.startswith(("VFWNU", "VFWNM", "VFWMACCBF16")):
        return fam.get("vbf16")
    if m.startswith("VAMO"):
        return fam.get("vamo")
    if m.startswith(("VRED", "VWRED")):
        return fam.get("vred")
    if m.startswith(("VCPOP", "VFIRST", "VMSBF", "VMSIF", "VMSOF")):
        return fam.get("vmaskbit")
    if m.startswith(("VLM", "VSM")):
        return fam.get("vmask")
    if m.startswith(("VSLIDE", "VRGATHER", "VSLIDE1")):
        return fam.get("vslide")
    if m.startswith(("VMV.X.S", "VMV.S.X", "VFMV")):
        return fam.get("vmv")
    if m.startswith(("VMSEQ", "VMSLT", "VMSLE", "VMSNE", "VMSGT", "VMSGE",
                     "VMAND", "VMNAND", "VMOR", "VMXOR", "VMORN", "VMXNOR")):
        return fam.get("vcmp")
    if m.startswith(("VSADD", "VSSUB", "VSSLL", "VSSRL", "VSSRA", "VSMUL",
                     "VSMACC", "VSMULH")):
        return fam.get("vsat")
    if m.startswith(("VLE", "VSE", "VLSEG", "VSSEG", "VLFF", "VLSB", "VSSB")):
        return fam.get("vle")
    if m.startswith(("VWADD", "VWADDU", "VWSUB", "VWSUBU", "VWACC",
                     "VWNSRL", "VNSRL", "VNSRA", "VNSLL", "VNCLIP", "VWMUL",
                     "VWMACC", "VWMSAC")):
        return fam.get("vwiden")
    if m.startswith("VF"):
        return fam.get("vfloat")
    if m.startswith(("VADD", "VSUB", "VAND", "VOR", "VXOR", "VSLL", "VSRL",
                     "VSRA", "VMIN", "VMAX", "VMUL", "VDIV", "VREM", "VMACC",
                     "VNMSAC", "VMADD", "VNMSUB", "VMERGE", "VCOMPRESS",
                     "VMV1R", "VMV2R", "VMV4R", "VMV8R")):
        return fam.get("vint")
    return None


def map_mnemonic(mn, names, by_up, fam):
    """返回该助记符对应的矩阵行索引（或 None）。RVV 族代表按族归并。"""
    u = norm(mn)
    if u in by_up:
        return by_up[u]
    idx = rvv_family(u, fam)
    if idx is not None:
        return idx
    return None


# ------------------------------------------------------------- objdump ------
def load_pc_map(objdump, elf):
    try:
        out = subprocess.run([objdump, "-d", "-M", "no-aliases", elf],
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                             check=False).stdout.decode("utf-8", "replace")
    except OSError as e:
        print(f"isa_cov: objdump 失败 {elf}: {e}", file=sys.stderr)
        return {}
    pc2mn = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 3 or not parts[0].endswith(":"):
            continue
        try:
            pc = int(parts[0][:-1], 16)
        except ValueError:
            continue
        mn = parts[2]
        if mn.startswith("."):      # 段/伪指令行
            continue
        # no-aliases 下 c.nop 展开为 c.addi zero,0；归回矩阵的 C.NOP 行
        if mn == "c.addi" and len(parts) > 3 and parts[3].startswith("zero,0"):
            mn = "c.nop"
        pc2mn[pc] = mn
    return pc2mn


def load_trace(path):
    pcs = []
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            p = line.split()
            if not p:
                continue
            try:
                pcs.append(int(p[0], 16))
            except ValueError:
                continue
    return pcs


# ---------------------------------------------------------------- build -----
def build(args):
    matrix = parse_matrix(args.matrix)
    names = [r["name"] for r in matrix]
    by_up, fam = row_lookup(names)
    cases = [c for c in args.cases.split(",") if c]
    cover = collections.defaultdict(set)          # 正向（退休语义执行）
    ncover = collections.defaultdict(set)         # 负向（异常提交：编码被判非法）
    unknown = collections.Counter()
    per_case = {}
    elf_dirs = args.elf_dir if isinstance(args.elf_dir, list) else [args.elf_dir]
    tr_dirs = args.trace_dir if isinstance(args.trace_dir, list) else [args.trace_dir]
    fault_dirs = (args.fault_dir if isinstance(getattr(args, "fault_dir", None), list)
                  else ([args.fault_dir] if getattr(args, "fault_dir", None) else []))
    for c in cases:
        elf = next((os.path.join(d, c, f"{c}.elf") for d in elf_dirs
                    if os.path.isfile(os.path.join(d, c, f"{c}.elf"))), None)
        tr = next((os.path.join(d, f"{c}.trace") for d in tr_dirs
                   if os.path.isfile(os.path.join(d, f"{c}.trace"))), None)
        if elf is None or tr is None:
            print(f"isa_cov: 跳过 {c}（缺 elf 或 trace）", file=sys.stderr)
            continue
        pc2mn = load_pc_map(args.objdump, elf)
        pcs = load_trace(tr)
        hit = set()
        miss = collections.Counter()
        for pc in pcs:
            mn = pc2mn.get(pc)
            if mn is None:
                miss[hex(pc)] += 1
                continue
            idx = map_mnemonic(mn, names, by_up, fam)
            if idx is None:
                unknown[norm(mn)] += 1
            else:
                hit.add(idx)
                cover[idx].add(c)
        nfault = 0
        fpath = next((os.path.join(d, f"{c}.fault") for d in fault_dirs
                      if os.path.isfile(os.path.join(d, f"{c}.fault"))), None)
        if fpath:
            for line in open(fpath, encoding="utf-8", errors="replace"):
                pr = line.split()
                if len(pr) < 3:
                    continue
                try:
                    epc = int(pr[0], 16); cause = int(pr[2], 16)
                except ValueError:
                    continue
                nfault += 1
                if cause not in (2, 3, 11):   # 只认非法指令 / 断点 / M 态 ecall
                    continue
                mn = pc2mn.get(epc)
                if mn is None:
                    continue
                idx = map_mnemonic(mn, names, by_up, fam)
                if idx is not None:
                    ncover[idx].add(c)
        per_case[c] = {"retired": len(pcs), "faults": nfault,
                       "rows": sorted(hit | set(ncover.keys()) & set()),
                       "pos_rows": sorted(hit), "neg_rows": sorted(
                           {i for i in ncover if c in ncover[i]}),
                       "unmapped_pc": len(miss)}
        unknown.update({f"<pc {k}>": v for k, v in miss.items()})
    rows = []
    for i, r in enumerate(matrix):
        pos = i in cover
        neg = (not pos) and (i in ncover)
        rows.append({
            "name": r["name"], "ext": r["ext"],
            "covered": pos or (i in ncover),
            "neg": neg,
            "cases": sorted(cover.get(i, set()) | ncover.get(i, set())),
        })
    # 覆盖判定不能把 RVV 族行算成"单条指令"；报告里按行统计即可。
    total = len(rows)
    covered = sum(1 for r in rows if r["covered"])
    covered_pos = sum(1 for r in rows if r["covered"] and not r["neg"])
    ext_stat = collections.OrderedDict()
    for r in rows:
        e = r["ext"] or "?"
        st = ext_stat.setdefault(e, {"total": 0, "covered": 0})
        st["total"] += 1
        st["covered"] += 1 if r["covered"] else 0
    result = {
        "title": args.title,
        "total": total, "covered": covered, "covered_pos": covered_pos,
        "cases": cases, "per_case": per_case,
        "unknown_mnemonics": dict(unknown.most_common(args.top_unknown)),
        "ext": ext_stat,
        "rows": rows,
    }
    if args.out:
        os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump(result, f, indent=1, ensure_ascii=False)
    if args.md:
        os.makedirs(os.path.dirname(os.path.abspath(args.md)), exist_ok=True)
        with open(args.md, "w", encoding="utf-8") as f:
            f.write(render_md(result))
    print(f"isa_cov: {args.title}: rows={total} covered={covered} "
          f"({covered * 100.0 / total:.1f}%) cases={len(per_case)}")
    return 0


def render_md(res):
    L = []
    L.append(f"# ISA 覆盖台账 — {res['title']}")
    L.append("")
    L.append(f"- 矩阵：`spec/design/iss_matrix_isa.md` §1/§2（去重后 **{res['total']}** 条）")
    L.append(f"- 覆盖：**{res['covered']} / {res['total']}**（{res['covered'] * 100.0 / res['total']:.1f}%）；"
             f"其中正向退休 {res.get('covered_pos', res['covered'])}，负向（编码被判非法）"
             f"{res['covered'] - res.get('covered_pos', res['covered'])}")
    L.append(f"- 用例（{len(res['cases'])}）：`{'`, `'.join(res['cases'])}`")
    L.append("- 口径：TB `+trace` 的退休观测 + objdump `-M no-aliases`；只统计真正退休的指令。")
    L.append("- RVV 行是手册的**族**粒度；族代表指令命中即记该族覆盖。")
    L.append("")
    L.append("## 按扩展")
    L.append("")
    L.append("| 扩展 | 已执行 / 总数 |")
    L.append("|---|---|")
    for e, st in res["ext"].items():
        L.append(f"| {e} | {st['covered']} / {st['total']} |")
    L.append("")
    L.append("## 逐条")
    L.append("")
    L.append("| # | 指令 | 扩展 | 执行 | 覆盖它的用例 |")
    L.append("|---|---|---|---|---|")
    for i, r in enumerate(res["rows"], 1):
        mark = ("neg" if r.get("neg") else "yes") if r["covered"] else "—"
        cs = ", ".join(r["cases"][:5]) + (" …" if len(r["cases"]) > 5 else "")
        L.append(f"| {i} | `{r['name']}` | {r['ext']} | {mark} | {cs or '—'} |")
    if res["unknown_mnemonics"]:
        L.append("")
        L.append("## 未映射的助记符（不在 337 矩阵内，top {}）".format(len(res["unknown_mnemonics"])))
        L.append("")
        L.append("| 助记符 | 退休次数 |")
        L.append("|---|---|")
        for k, v in res["unknown_mnemonics"].items():
            L.append(f"| `{k}` | {v} |")
    L.append("")
    return "\n".join(L)


# ----------------------------------------------------------------- diff -----
def diff(args):
    before = json.load(open(args.before, encoding="utf-8"))
    after = json.load(open(args.after, encoding="utf-8"))
    b = {r["name"]: r for r in before["rows"]}
    a = {r["name"]: r for r in after["rows"]}
    newly = [n for n in a if a[n]["covered"] and not b.get(n, {}).get("covered")]
    lost = [n for n in a if not a[n]["covered"] and b.get(n, {}).get("covered")]
    L = []
    L.append("# ISA 覆盖增量 — {} → {}".format(before["title"], after["title"]))
    L.append("")
    L.append(f"- before：**{before['covered']} / {before['total']}**")
    L.append(f"- after ：**{after['covered']} / {after['total']}**")
    L.append(f"- 新增执行：**+{len(newly)}**；回退：{len(lost)}")
    L.append("")
    L.append("## 按扩展 before → after")
    L.append("")
    L.append("| 扩展 | before | after | delta |")
    L.append("|---|---|---|---|")
    for e in after["ext"]:
        bs = before["ext"].get(e, {}).get("covered", 0)
        as_ = after["ext"][e]["covered"]
        L.append(f"| {e} | {bs} / {after['ext'][e]['total']} | {as_} / {after['ext'][e]['total']} | +{as_ - bs} |")
    L.append("")
    L.append("## 新增执行的指令")
    L.append("")
    L.append("| 指令 | 扩展 | 证据 | 覆盖它的新用例 |")
    L.append("|---|---|---|---|")
    for n in newly:
        old = set(b.get(n, {}).get("cases", []))
        newc = [c for c in a[n]["cases"] if c not in old]
        kind = "neg" if a[n].get("neg") else "pos"
        L.append(f"| `{n}` | {a[n]['ext']} | {kind} | {', '.join(newc[:5])}{' …' if len(newc) > 5 else ''} |")
    if lost:
        L.append("")
        L.append("## 回退（before 有 / after 无）")
        L.append("")
        for n in lost:
            L.append(f"- `{n}`")
    L.append("")
    md = "\n".join(L)
    if args.md:
        os.makedirs(os.path.dirname(os.path.abspath(args.md)), exist_ok=True)
        open(args.md, "w", encoding="utf-8").write(md)
    print(f"isa_cov diff: before={before['covered']} after={after['covered']} "
          f"new=+{len(newly)} lost={len(lost)}")
    return 0


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd")
    b = sub.add_parser("build")
    b.add_argument("--matrix", default="spec/design/iss_matrix_isa.md")
    b.add_argument("--objdump", required=True)
    b.add_argument("--elf-dir", required=True, action="append",
                   help="<dir>/<case>/<case>.elf（可重复，按序查找）")
    b.add_argument("--trace-dir", required=True, action="append",
                   help="<dir>/<case>.trace（可重复，按序查找）")
    b.add_argument("--cases", required=True)
    b.add_argument("--fault-dir", action="append", default=[],
                   help="<dir>/<case>.fault（+fault_trace 产物，可重复）")
    b.add_argument("--title", default="ISA coverage")
    b.add_argument("--out", default="")
    b.add_argument("--md", default="")
    b.add_argument("--top-unknown", type=int, default=30)
    b.set_defaults(func=build)
    d = sub.add_parser("diff")
    d.add_argument("--before", required=True)
    d.add_argument("--after", required=True)
    d.add_argument("--md", default="")
    d.set_defaults(func=diff)
    args = ap.parse_args(argv)
    if not getattr(args, "func", None):
        ap.print_help()
        return 2
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
