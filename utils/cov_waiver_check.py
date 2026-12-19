#!/usr/bin/env python3
"""cov_waiver_check.py — uncovered.tsv 与 coverage_waivers.tsv 交叉校验。

输入
  --uncovered  URG 解析出的 uncovered.tsv（表头 file line type count item）
  --waivers    plan/coverage_waivers.tsv（表头
               id file line type cls reason evidence owner；id/cls 可省）
               cls 取值：
                 a = 结构性不可达（SIM-only 探针/断言、rtl/gen Pif 生成物、
                     ENABLE_RVV=0 等参数门控、实现绑定的防御分支）
                 b = 既有 unit TB 可达（unit 语料实测仍不可达的少数节点）
                 c = 其余需补 directed 用例或附实测说明

输出
  原始 / waived / residual 三类计数（按 type 分组）；waiver 按 cls 计数；
  stale waiver（waiver 指向 uncovered 中不存在的行）与重复 waiver 报警；
  --emit-residual 写残差 TSV。

退出码
  0 = 目标类型（默认 line,branch,fsm）residual 为空、cls 合法且无 stale/重复
  1 = 仍有 residual 或 waiver 台账异常
  2 = 参数/文件错误

用法
  python3 utils/cov_waiver_check.py \
      --uncovered logs/coverage/latest/uncovered.tsv \
      --waivers plan/coverage_waivers.tsv
"""
import argparse
import sys
from collections import Counter, defaultdict
from pathlib import Path

DEFAULT_TYPES = "line,branch,fsm"


def read_tsv(path):
    rows = []
    hdr = None
    for ln in Path(path).read_text(errors="replace").splitlines():
        if not ln.strip():
            continue
        f = ln.split("\t")
        if hdr is None:
            hdr = f
            continue
        rows.append(dict(zip(hdr, f)))
    if hdr is None:
        raise SystemExit("empty file: %s" % path)
    return hdr, rows


def key(r):
    return (r.get("file", ""), str(int(r.get("line", "0"))),
            r.get("type", ""))


def expand_lines(spec):
    """line 列支持单值、逗号列表与闭区间（如 120-135,140）。"""
    out = set()
    for part in spec.replace(" ", "").split(","):
        if not part:
            continue
        if "-" in part:
            a, b = part.split("-", 1)
            out.update(range(int(a), int(b) + 1))
        else:
            out.add(int(part))
    return out


def expand_waiver(r):
    f = r.get("file", "")
    t = r.get("type", "").strip()
    try:
        lines = expand_lines(r.get("line", ""))
    except ValueError:
        lines = set()
    return set((f, str(ln), t) for ln in lines)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--uncovered", required=True)
    ap.add_argument("--waivers", required=True)
    ap.add_argument("--types", default=DEFAULT_TYPES)
    ap.add_argument("--emit-residual", default="")
    args = ap.parse_args()

    types = set(t for t in args.types.split(",") if t)
    try:
        _, unc = read_tsv(args.uncovered)
        whdr, wav = read_tsv(args.waivers)
    except OSError as e:
        print("error: %s" % e, file=sys.stderr)
        return 2
    for col in ("file", "line", "type"):
        if col not in whdr:
            print("error: waivers 缺列 %s（表头 %s）" % (col, whdr), file=sys.stderr)
            return 2

    unc_rows = [r for r in unc if r.get("type") in types]
    unc_keys = set(key(r) for r in unc_rows)
    raw = Counter(r["type"] for r in unc_rows)          # 行数
    loc = Counter(k[2] for k in unc_keys)               # 位置数（file,line,type 去重）

    wav_keys = Counter()
    cls_by_key = {}
    bad_cls = []
    has_cls = "cls" in whdr
    for r in wav:
        if r.get("type") in types:
            c = r.get("cls", "").strip()
            if has_cls and c not in ("a", "b", "c"):
                bad_cls.append((r.get("id", "?"), c))
            for k in expand_waiver(r):
                wav_keys[k] += 1
                cls_by_key[k] = c
    dup = sorted(k for k, n in wav_keys.items() if n > 1)
    wav_set = set(wav_keys)
    stale = sorted(wav_set - unc_keys)
    waived = unc_keys & wav_set
    residual = unc_keys - wav_set
    # 非 (a) 类必须逐条有归属：reason + evidence 均非空（b/c 需要可复核的实测/
    # 用例/接线说明；a 类已由机制名覆盖，只要求 reason）。
    bad_attr = []
    if has_cls:
        for r in wav:
            c = r.get("cls", "").strip()
            if c in ("b", "c"):
                if not r.get("reason", "").strip() or not r.get("evidence", "").strip():
                    bad_attr.append((r.get("id", "?"), c))

    print("uncovered: %s" % args.uncovered)
    print("waivers  : %s" % args.waivers)
    print("%-8s %8s %8s %8s %8s %8s" % ("type", "rows", "locs", "waived",
                                        "residual", "stale"))
    tot = Counter()
    for t in sorted(types):
        r = raw.get(t, 0)
        lc = loc.get(t, 0)
        w = sum(1 for k in waived if k[2] == t)
        res = sum(1 for k in residual if k[2] == t)
        st = sum(1 for k in stale if k[2] == t)
        tot.update(rows=r, locs=lc, waived=w, residual=res, stale=st)
        print("%-8s %8d %8d %8d %8d %8d" % (t, r, lc, w, res, st))
    print("%-8s %8d %8d %8d %8d %8d" % ("TOTAL", tot["rows"], tot["locs"],
                                        tot["waived"], tot["residual"],
                                        tot["stale"]))

    if has_cls:
        cc = Counter(cls_by_key[k] for k in waived)
        print("waived by cls: a=%d b=%d c=%d（closure: a 结构性不可达 / b unit TB 实测仍不可达 / c 需补 directed）"
              % (cc.get("a", 0), cc.get("b", 0), cc.get("c", 0)))
        print("waiver rows: %d（展开后位置 %d）" % (len(wav), len(wav_set)))
    else:
        print("WARN: waivers 无 cls 列，跳过分类校验")

    if dup:
        print("WARN: 重复 waiver %d 条（前 5：%s）" % (len(dup), dup[:5]))
    if stale:
        print("WARN: stale waiver %d 条（前 5：%s）" % (len(stale), stale[:5]))
    if bad_cls:
        print("WARN: cls 非法 %d 条（前 5：%s；只允许 a/b/c）"
              % (len(bad_cls), bad_cls[:5]))
    if bad_attr:
        print("WARN: b/c 类缺 reason/evidence %d 条（前 5：%s）"
              % (len(bad_attr), bad_attr[:5]))

    if args.emit_residual:
        out = Path(args.emit_residual)
        out.parent.mkdir(parents=True, exist_ok=True)
        with out.open("w") as fh:
            fh.write("file\tline\ttype\tcount\titem\n")
            for r in unc:
                if r.get("type") in types and key(r) in residual:
                    fh.write("%s\t%s\t%s\t%s\t%s\n" % (
                        r["file"], r["line"], r["type"], r.get("count", ""),
                        r.get("item", "")))
        print("residual -> %s" % out)

    by_file = defaultdict(int)
    for k in residual:
        by_file[k[0]] += 1
    if by_file:
        print("\nresidual by file:")
        for f, n in sorted(by_file.items(), key=lambda kv: -kv[1]):
            print("%6d  %s" % (n, f))

    ok = not residual and not stale and not dup and not bad_cls and not bad_attr
    print("\nRESULT: %s" % ("OK（目标类型全部有归属，cls 合法）" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
