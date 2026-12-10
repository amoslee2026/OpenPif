#!/usr/bin/env python3
"""ledger_review_check.py —— `plan/ongoing/ledger_review.tsv` 结构守卫 + quarantine 逐字节自检。

本机 `python3` 是 **3.6**：不得使用 `from __future__ import annotations`、`text=`/`capture_output=`
（3.7）与海象运算符；本文件只用 3.6 可用语法。

**cwd 健壮性**：仓库根一律由 `git rev-parse --show-toplevel` 解析（失败才回退到脚本位置），
`--file/--quarantine/--main-path` 的相对路径**相对仓库根**解析，报错一律打印**绝对路径**。
目的：避免「在错的 worktree 里跑出 -1 却看起来像通过」。

检什么（对应 2026-11-29 的 15 行「字符级 tab 化」事故：原行 `I-335<TAB>tooling…`
被写成「每个字符后插一个 TAB」，字段数暴涨到 200~800）：
  1. `id` 形如 `<前缀>-<段…>`（`I-335` / `I-346a` / `B-01` / `EV-vendor19-main-7f…` / `I-000-pointer`）；
  2. 列数：**表头 5 列是锚**（`id/severity/slug/description/status`）——**不得改成 7 列**：
     `utils/taskboard.py` L28-29 用 `dict(zip(hdr, ln.split("\t")))`，表头一旦变 7 列，306 行 legacy
     的 `status` 会被映射到 `owner`、`evidence` 映射到 `status`，直接污染任务板 open 项提取（要改表头
     必须同步补齐 306 行，属台账大规模改写，风险远大于收益）；
     7 列行（`id/severity/slug/description/owner/status/evidence`）允许并存，末尾汇总一行；
     列数 ∉ {5,7} 的离群行只打印**聚合一行** `outlier rows (cols∉{5,7}): N — 见 --strict`，逐行明细仅 `--strict`；
     `warns` 与离群行**永不参与 rc**；
  3. `id` 全文件唯一；
  4. 无「字符 tab 化」：一行内**连续 ≥8 个单字符字段**（空字段也算）或单字符字段合计 ≥8 —— 判**错误**；
  5. `severity` 非空、不是纯数字。

用法（rc 取法：脚本自身不依赖管道）：
    python3 utils/ledger_review_check.py || exit 1
    python3 utils/ledger_review_check.py --strict
    python3 utils/ledger_review_check.py --verify-quarantine HEAD \
        --quarantine plan/ongoing/corrupt/ledger_review_20261129.tsv
    python3 utils/ledger_review_check.py --selftest            # 三例自检（a 正向 + b/c 负向）
退出码：0 = 合规；1 = 有违规 / 自检不过；2 = 主表读不到。

`--verify-quarantine <gitrev>`：A. roundtrip `"\\t".join(text_exact) == 原坏行`；
B. match `text_exact == 原坏行[::2]`；另校验 id 对齐与行数相等。
`--selftest [--selftest-rev REV]`：(a) 正向必须 15/15 且 rc=0；(b) 篡改 text_exact 一字符必须
报 roundtrip/match 失败；(c) 主表注入一条字符 tab 化行必须 errors>0。三例全过才 rc=0。
"""
import argparse
import csv
import os
import re
import shutil
import subprocess
import sys
import tempfile

ID_RE = re.compile(r"^[A-Za-z][A-Za-z0-9]*(?:-[A-Za-z0-9_.]+)+$")
CANON7 = ["id", "severity", "slug", "description", "owner", "status", "evidence"]
LEGACY5 = ["id", "severity", "slug", "description", "status"]
THIN = 1            # 单字符字段判定：len <= THIN
RUN_MAX = 8         # 连续单字符字段上限（达到即判 tab 化）
DEFAULT = "plan/ongoing/ledger_review.tsv"
DEFAULT_Q = "plan/ongoing/corrupt/ledger_review_20261129.tsv"
BAD_PREFIX = "I"    # 坏行特征：原行以 `I-<数字>` 开头，tab 化后首字段退化成单个 `I`


# ------------------------------------------------------------------ 根与路径
def _run(argv, cwd):
    p = subprocess.Popen(argv, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out, err = p.communicate()
    return p.returncode, out.decode("utf-8", "replace"), err.decode("utf-8", "replace")


def repo_root(fallback):
    """仓库根 = `git rev-parse --show-toplevel`（失败才回退脚本所在仓的上一级）。"""
    try:
        rc, out, _err = _run(["git", "rev-parse", "--show-toplevel"], fallback)
        if rc == 0 and out.strip():
            return out.strip()
    except OSError:
        pass
    return fallback


def resolve(path, root):
    """相对路径一律相对**仓库根**解析；绝对路径原样返回。"""
    return path if os.path.isabs(path) else os.path.join(root, path)


def read_tsv(path):
    """按 CSV 语义读 TSV（quarantine 的 text 列含原列 TAB，用引号包裹）。"""
    with open(path, encoding="utf-8", errors="ignore", newline="") as f:
        return [r for r in csv.reader(f, delimiter="\t") if r]


def write_tsv(path, rows):
    with open(path, "w", encoding="utf-8", newline="") as f:
        w = csv.writer(f, delimiter="\t", lineterminator="\n", quoting=csv.QUOTE_MINIMAL)
        for r in rows:
            w.writerow(r)


# ------------------------------------------------------------------ 结构检查
def check(path, strict=False):
    """返回 (errors, warns, info, counts)。纯读，不写盘。"""
    errors, warns, info = [], [], {}
    try:
        rows = read_tsv(path)
    except IOError:
        return ["读不到 %s" % os.path.abspath(path)], warns, info, {}
    if not rows:
        return ["文件为空：%s" % os.path.abspath(path)], warns, info, {}
    header, body = rows[0], rows[1:]
    # 主表表头带括注（`slug（旧行此列为 file_line）` 等）⇒ 比对前按 `（` / `(` 截断取基名
    base = [re.split(r"[（(]", c.strip(), maxsplit=1)[0].strip() for c in header]
    if base == CANON7:
        info["header"] = "canonical-7"
    elif base == LEGACY5:
        info["header"] = "legacy-5(allowed)"
    else:
        info["header"] = "%d-col(other)" % len(header)
        warns.append("表头基名既非规范 7 列也非旧 5 列：%s" % base)
    n5 = n7 = nother = 0
    rows5, rows7, outliers = [], [], []
    seen = {}
    for lineno, f in enumerate(body, 2):
        nf = len(f)
        if nf == 7:
            n7 += 1
            if strict:
                rows7.append("L%d 7-col" % lineno)
        elif nf == 5:
            n5 += 1
            if strict:
                rows5.append("L%d legacy 5-col" % lineno)
        else:
            nother += 1
            outliers.append("L%d 列数 %d（离群，存量数据不改）：%s" % (lineno, nf, "\t".join(f)[:60]))
        rid = f[0] if f else ""
        if not ID_RE.match(rid):
            errors.append("L%d 首字段不是 id 形式：%r" % (lineno, rid[:40]))
        elif rid in seen:
            errors.append("L%d id 重复 %s（首次见 L%d）" % (lineno, rid, seen[rid]))
        else:
            seen[rid] = lineno
        run = best = thin_n = 0
        for cell in f:
            if len(cell) <= THIN:
                thin_n += 1
                run += 1
                best = max(best, run)
            else:
                run = 0
        if best >= RUN_MAX or thin_n >= RUN_MAX:
            errors.append("L%d 疑似字符 tab 化：连续单字符字段 %d / 合计 %d / 列数 %d"
                          % (lineno, best, thin_n, nf))
        sev = f[1].strip() if nf > 1 else ""
        if not sev:
            errors.append("L%d severity 为空" % lineno)
        elif sev.isdigit():
            errors.append("L%d severity 是纯数字 %r（tab 化残留）" % (lineno, sev))
    info["n5"], info["n7"], info["nother"] = n5, n7, nother
    info["rows5"], info["rows7"], info["outliers"] = rows5, rows7, outliers
    return errors, warns, info, {"rows": len(body)}


# ------------------------------------------------------------------ quarantine 自检
def _git_show(rev, relpath, root):
    rc, out, err = _run(["git", "show", "%s:%s" % (rev, relpath)], root)
    if rc != 0:
        return None, (err.strip() or "rc=%d" % rc)
    return out, None


def bad_rows_of(rev, relpath, root):
    old, err = _git_show(rev, relpath, root)
    if old is None:
        return None, err
    return [ln for ln in old.split("\n") if ln.split("\t")[0] == BAD_PREFIX], None


def verify_quarantine(rev, qpath, relpath, root):
    """两步逐字节自检：roundtrip + match。返回 (errors, stats)。"""
    errors = []
    bad, err = bad_rows_of(rev, relpath, root)
    if bad is None:
        return ["git show %s:%s 失败：%s" % (rev, relpath, err)], {}
    try:
        qrows = read_tsv(qpath)
    except IOError:
        return ["读不到 quarantine：%s" % os.path.abspath(qpath)], {}
    if not qrows:
        return ["quarantine 为空：%s" % os.path.abspath(qpath)], {}
    qhdr, qbody = qrows[0], qrows[1:]
    try:
        i_id, i_tx = qhdr.index("id"), qhdr.index("text_exact")
    except ValueError:
        return ["quarantine 表头缺 id/text_exact：%s（%s）" % (qhdr, os.path.abspath(qpath))], {}
    if len(qbody) != len(bad):
        errors.append("行数不符：quarantine=%d 原坏行=%d（%s）"
                      % (len(qbody), len(bad), os.path.abspath(qpath)))
    rt = mt = 0
    for idx, (row, orig) in enumerate(zip(qbody, bad), 1):
        text = row[i_tx] if i_tx < len(row) else ""
        exact = orig[::2]
        if "\t".join(text) == orig:
            rt += 1
        else:
            errors.append("qL%d roundtrip 失败（\"\\t\".join(text_exact) != 原坏行）" % (idx + 1))
        if text == exact:
            mt += 1
        else:
            errors.append("qL%d match 失败（text_exact != 原坏行[::2]）" % (idx + 1))
        if i_id < len(row) and row[i_id] != exact.split("\t")[0]:
            errors.append("qL%d id 不符：quarantine=%r 原坏行=%r"
                          % (idx + 1, row[i_id], exact.split("\t")[0]))
    stats = {"bad": len(bad), "q": len(qbody), "rt": rt, "mt": mt}
    return errors, stats


# ------------------------------------------------------------------ selftest
def _find_rev_with_bad_rows(root, relpath, prefer):
    """找「主表里还留着坏行」的 rev（默认从 HEAD 往前 20 个），供正向用例使用。"""
    if prefer:
        return prefer
    rc, out, _err = _run(["git", "rev-list", "--max-count=20", "HEAD"], root)
    if rc != 0:
        return None
    for rev in out.split():
        bad, err = bad_rows_of(rev, relpath, root)
        if bad:
            return rev
    return None


def selftest(root, main_rel, qpath, rev):
    """三例：a 正向 / b 篡改 text_exact / c 主表注入字符 tab 化行。返回 (ok, lines)。"""
    lines = []
    ok = True
    tmpd = tempfile.mkdtemp(prefix="ledger_selftest_")
    try:
        rev_use = _find_rev_with_bad_rows(root, main_rel, rev)
        if not rev_use:
            ok = False
            lines.append("FAIL a: 找不到仍含坏行的 rev（试 --selftest-rev），main=%s"
                         % resolve(main_rel, root))
        else:
            errs, st = verify_quarantine(rev_use, qpath, main_rel, root)
            good = (not errs) and st.get("bad", 0) > 0 and st.get("rt") == st.get("bad") and st.get("mt") == st.get("bad")
            ok &= bool(good)
            lines.append("%s a(正向 %s): bad=%s q=%s roundtrip=%s/%s match=%s/%s errors=%d"
                         % ("PASS" if good else "FAIL", rev_use, st.get("bad"), st.get("q"),
                            st.get("rt"), st.get("bad"), st.get("mt"), st.get("bad"), len(errs)))
            # b) 篡改 text_exact 一字符（tmp 副本）
            qb = os.path.join(tmpd, "q_tampered.tsv")
            rows = read_tsv(qpath)
            i_tx = rows[0].index("text_exact")
            cell = rows[1][i_tx]
            j = len(cell) // 2
            rows[1][i_tx] = cell[:j] + ("X" if cell[j] != "X" else "Y") + cell[j + 1:]
            write_tsv(qb, rows)
            errs_b, st_b = verify_quarantine(rev_use, qb, main_rel, root)
            hit = [e for e in errs_b if "roundtrip" in e or "match" in e]
            good_b = bool(hit) and st_b.get("rt", 0) < st_b.get("bad", 0)
            ok &= good_b
            lines.append("%s b(篡改 text_exact): errors=%d roundtrip=%s/%s match=%s/%s 首个=%s"
                         % ("PASS" if good_b else "FAIL", len(errs_b),
                            st_b.get("rt"), st_b.get("bad"), st_b.get("mt"), st_b.get("bad"),
                            (hit[0][:60] if hit else "-")))
        # c) 主表注入一条字符 tab 化行（tmp 副本）
        #    基线先剔掉现存坏行（首字段恰为 `I`），使断言口径固定为「只多出注入的那 1 行 ⇒ 2 条错误
        #    （首字段非 id + 字符 tab 化）」，不随主表是否已迁移而漂移。
        src = resolve(main_rel, root)
        with open(src, encoding="utf-8", errors="ignore") as f:
            raw = f.read().split("\n")
        base = [ln for ln in raw if ln.strip() and ln.split("\t")[0] != BAD_PREFIX]
        mc = os.path.join(tmpd, "m_injected.tsv")
        with open(mc, "w", encoding="utf-8") as f:
            f.write("\n".join(base) + "\n")
            f.write("\t".join("I-999-selftest-injected") + "\n")
        errs_c, _w, _i, _c = check(mc)
        injected = [e for e in errs_c if "字符 tab 化" in e]
        good_c = len(injected) == 1 and len(errs_c) == 2
        ok &= good_c
        lines.append("%s c(注入字符 tab 化行): errors=%d 其中 tab 化判定=%d 首个=%s"
                     % ("PASS" if good_c else "FAIL", len(errs_c), len(injected),
                        (errs_c[0][:70] if errs_c else "-")))
    finally:
        shutil.rmtree(tmpd, ignore_errors=True)
    return ok, lines


# ------------------------------------------------------------------ main
def _resolve_quarantine(explicit, root):
    """quarantine 路径解析：显式优先；否则默认名，缺失时在 corrupt/ 下按
    `ledger_review*20261129.tsv` 唯一命中兜底（避免调用方记文件名）。"""
    if explicit:
        return resolve(explicit, root)
    p = resolve(DEFAULT_Q, root)
    if os.path.isfile(p):
        return p
    import glob
    cands = sorted(glob.glob(os.path.join(os.path.dirname(p),
                                          "ledger_review*20261129.tsv")))
    if len(cands) == 1:
        return cands[0]
    return p


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="ledger_review.tsv 结构守卫（列数 / id / 唯一性 / 字符 tab 化）+ quarantine 逐字节自检")
    ap.add_argument("--file", default=None, help="主表路径（相对路径按仓库根解析），默认 %s" % DEFAULT)
    ap.add_argument("--strict", action="store_true", help="逐行打印 legacy 5 列 / 7 列的明细")
    ap.add_argument("--quiet", action="store_true", help="只打印汇总")
    ap.add_argument("--verify-quarantine", metavar="GITREV", default=None,
                    help="对该 rev 的主表做 roundtrip/match 两步逐字节自检")
    ap.add_argument("--quarantine", default=None, help="quarantine 路径，默认 %s" % DEFAULT_Q)
    ap.add_argument("--main-path", default=DEFAULT, help="git 里的主表相对路径（默认 %s）" % DEFAULT)
    ap.add_argument("--selftest", action="store_true", help="三例自检（正向 + 两条负向），全过才 rc=0")
    ap.add_argument("--selftest-rev", default=None, help="--selftest 正向用例使用的 rev（默认自动回溯）")
    a = ap.parse_args(argv)

    root = repo_root(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    path = resolve(a.file or DEFAULT, root)
    qpath = _resolve_quarantine(a.quarantine, root)

    if a.selftest:
        ok, lines = selftest(root, a.main_path, qpath, a.selftest_rev)
        for line in lines:
            print("[selftest] %s" % line)
        print("[selftest] root=%s main=%s quarantine=%s" % (root, path, qpath))
        return 0 if ok else 1

    if not os.path.isfile(path):
        print("ERROR: 读不到 %s" % path, file=sys.stderr)
        return 2

    errors, warns, info, cnt = check(path, a.strict)
    if not a.quiet:
        for e in errors:
            print("ERROR %s" % e)
        for w in warns[:10]:
            print("WARN  %s" % w)
        if len(warns) > 10:
            print("WARN  …另有 %d 条离群告警" % (len(warns) - 10))
        if a.strict:
            for line in info.get("rows5", []):
                print("INFO  %s" % line)
            for line in info.get("rows7", []):
                print("INFO  %s" % line)
            for line in info.get("outliers", []):
                print("INFO  %s" % line)

    qerrs, qstats = [], {}
    if a.verify_quarantine:
        qerrs, qstats = verify_quarantine(a.verify_quarantine, qpath, a.main_path, root)
        if not a.quiet:
            for e in qerrs:
                print("ERROR %s" % e)
        print("[quarantine] rev=%s bad_rows_in_prev=%d quarantine_rows=%d "
              "roundtrip_exact=%d/%d quarantine_match=%d/%d"
              % (a.verify_quarantine, qstats.get("bad", -1), qstats.get("q", -1),
                 qstats.get("rt", 0), qstats.get("bad", 0),
                 qstats.get("mt", 0), qstats.get("bad", 0)))

    print("[ledger_review_check] root=%s" % root)
    print("[ledger_review_check] %s rows=%d header=%s errors=%d warns=%d"
          % (path, cnt.get("rows", 0), info.get("header", "?"), len(errors) + len(qerrs), len(warns)))
    print("[ledger_review_check] 5-col rows: %d (anchor schema) | 7-col rows: %d (allowed)"
          % (info.get("n5", 0), info.get("n7", 0)))
    print("[ledger_review_check] outlier rows (cols∉{5,7}): %d — 见 --strict" % info.get("nother", 0))
    return 1 if (errors or qerrs) else 0


if __name__ == "__main__":
    sys.exit(main())
