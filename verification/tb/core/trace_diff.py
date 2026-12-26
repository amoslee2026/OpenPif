#!/usr/bin/env python3
# trace_diff.py — RTL retire trace 与 ISS 轨迹对拍
#
# 输入两种行格式（其它行一律忽略，所以 ISS 的 `st[...]`/`ld[...]` 明细行不影响）：
#   RTL : pc=80000000 inst=00001297 rd=00 wdata=0000000080001000 priv=3 lane=0 cyc=1234
#   ISS : pc=0x80000000 w=00001297 auipc rd=5 rs1=0 rs2=0 imm=4096 | ...  （--trace-pc）
#
# RTL 侧是**每拍整组**（最多 6 lane）按 lane 顺序扁平化后的序列：TB 每拍写
# retire_vec_valid 的全部有效 lane（lane 0 = 程序序最旧），digits 顺序即程序序。
# `lane`/`cyc` 是可选尾字段（本 harness 会写）；带它们时本脚本额外校验「同一 cycle
# 内 lane 从 0 连续递增、cycle 不回退」，用来证明展开顺序没有丢/重排 lane。
#
# 比较字段：pc、inst、rd（ISS 的 `--trace-pc` 不打印写回值，wdata 无从比较；
# 需要 wdata 时请用 models/model_v2/cmd/iss 的 Python/Go 扩展，本脚本提供 --no-rd 兜底）。
#
# 退出码：0 = 前缀一致（默认允许 RTL 尾部多出 tohost 之后仍在流水的若干条）；
#         1 = 有不一致；2 = 输入/参数错误。
#
# 用法:
#   python3 verification/tb/core/trace_diff.py --rtl logs/rtl_core/latest/trace.log \
#                                 --iss /tmp/iss_trace.log
#   ... --strict        # 要求两侧条数完全相同
#   ... --limit 1000    # 只比较前 1000 条
import argparse
import re
import sys

RTL_RE = re.compile(
    r"^pc=([0-9a-fA-F]+)\s+inst=([0-9a-fA-F]+)\s+rd=(\d+)\s+wdata=([0-9a-fA-F]+)\s+priv=(\d+)"
    r"(?:\s+lane=(\d+)\s+cyc=(\d+))?")
ISS_RE = re.compile(
    r"^pc=0x([0-9a-fA-F]+)\s+w=([0-9a-fA-F]+)\s+\S+\s+rd=(\d+)")
ISS_ALT_RE = re.compile(
    r"^pc=([0-9a-fA-F]+)\s+inst=([0-9a-fA-F]+)\s+rd=(\d+)")


def read_rtl(path):
    out = []
    with open(path, "r", errors="replace") as f:
        for ln, line in enumerate(f, 1):
            m = RTL_RE.match(line.rstrip("\n"))
            if m:
                out.append((int(m.group(1), 16), int(m.group(2), 16), int(m.group(3)),
                            int(m.group(4), 16), int(m.group(5)), ln,
                            int(m.group(6)) if m.group(6) is not None else None,
                            int(m.group(7)) if m.group(7) is not None else None))
    return out


def check_lane_order(rtl):
    """RTL trace 是「每拍整组、lane 0..n-1」扁平化后的序列。

    行里带 lane=/cyc= 时校验：同一 cyc 内 lane 必须从 0 连续递增，cyc 不得回退。
    这样 trace_diff 自己就能证明展开顺序 == 程序序（丢 lane/重排会立刻报出来）。
    """
    prev_cyc = -1
    exp_lane = 0
    for r in rtl:
        cyc, lane = r[7], r[6]
        if lane is None or cyc is None:
            continue
        if cyc < prev_cyc:
            return "line %d: cyc=%d 回退（上一条 %d）" % (r[5], cyc, prev_cyc)
        if cyc != prev_cyc:
            prev_cyc, exp_lane = cyc, 0
        if lane != exp_lane:
            return "line %d: cyc=%d lane=%d，期望 lane=%d（组内不连续）" % (
                r[5], cyc, lane, exp_lane)
        exp_lane += 1
    return None


def read_iss(path):
    out = []
    with open(path, "r", errors="replace") as f:
        for ln, line in enumerate(f, 1):
            line = line.rstrip("\n")
            m = ISS_RE.match(line) or ISS_ALT_RE.match(line)
            if m:
                out.append((int(m.group(1), 16), int(m.group(2), 16), int(m.group(3)), ln))
    return out


def main():
    ap = argparse.ArgumentParser(description="RTL retire trace vs ISS trace")
    ap.add_argument("--rtl", required=True, help="RTL trace.log")
    ap.add_argument("--iss", required=True, help="ISS 轨迹（stderr，--trace-pc）")
    ap.add_argument("--limit", type=int, default=0, help="只比较前 N 条（0=全部）")
    ap.add_argument("--strict", action="store_true", help="要求条数完全相同")
    ap.add_argument("--allow-rtl-extra", type=int, default=8,
                    help="RTL 允许比 ISS 多出的条数上限（默认 8，tohost 后流水）")
    ap.add_argument("--no-rd", action="store_true", help="不比较 rd 字段")
    args = ap.parse_args()

    try:
        rtl = read_rtl(args.rtl)
        iss = read_iss(args.iss)
    except OSError as e:
        print("trace_diff: %s" % e, file=sys.stderr)
        return 2

    if not rtl:
        print("trace_diff: RTL trace 里没有匹配行: %s" % args.rtl, file=sys.stderr)
        return 2
    if not iss:
        print("trace_diff: ISS trace 里没有匹配行: %s" % args.iss, file=sys.stderr)
        return 2

    lane_err = check_lane_order(rtl)
    if lane_err:
        print("trace_diff: RTL trace lane 展开顺序错误: %s" % lane_err, file=sys.stderr)
        return 2

    n = min(len(rtl), len(iss))
    if args.limit > 0:
        n = min(n, args.limit)

    for i in range(n):
        r = rtl[i]
        s = iss[i]
        if r[0] != s[0] or r[1] != s[1] or (not args.no_rd and r[2] != s[2]):
            cyc = "" if r[7] is None else " cyc=%d lane=%d" % (r[7], r[6])
            print("MISMATCH at #%d" % (i + 1))
            print("  RTL (line %d%s): pc=%016x inst=%08x rd=%d"
                  % (r[5], cyc, r[0], r[1], r[2]))
            print("  ISS (line %d): pc=%016x inst=%08x rd=%d" % (s[3], s[0], s[1], s[2]))
            return 1

    matched = n
    extra = len(rtl) - len(iss)
    if args.strict and extra != 0:
        print("MISMATCH count: rtl=%d iss=%d (--strict)" % (len(rtl), len(iss)))
        return 1
    if extra > args.allow_rtl_extra:
        print("MISMATCH count: rtl=%d iss=%d（RTL 多出 %d 条 > 允许 %d）"
              % (len(rtl), len(iss), extra, args.allow_rtl_extra))
        return 1
    if len(iss) > len(rtl) and args.limit == 0:
        print("MISMATCH count: ISS 比 RTL 多 %d 条" % (len(iss) - len(rtl)))
        return 1

    print("TRACE MATCH %d instructions (rtl=%d iss=%d, extra_rtl=%d)"
          % (matched, len(rtl), len(iss), extra))
    return 0


if __name__ == "__main__":
    sys.exit(main())
