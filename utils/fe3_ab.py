#!/usr/bin/env python3
"""fe3_ab.py — 对比两次 `+fe3`/`+fe3b` 仿真的 `[fe3]`/`[fe3b]` 行，给 A/B 验收表。

用法：python3 utils/fe3_ab.py <A.log> <B.log> [--base-cycles N] [--cyc-a N --cyc-b N]
也接受 `[core] PASS ... cycles=<N>` 行自动取 cycles。
判据（Main 2026-11-25 定）：正确性（alarm_real==0 && crc_ok）&& i10 降 ≥1% && `redir_pend` 显著降；
`noid@redir` 只作信息量指标（exec 拍 F1 上是错路径组，被 hold 无害）。
"""
import re
import sys


def grab(path):
    t = open(path, errors='replace').read()
    d = {}
    m = re.search(r'\[fe3\] n=(\d+) timeout=(\d+) \| mean: R1=([\d.]+) R2=([\d.]+) R3=([\d.]+) '
                  r'ibuf=([\d.]+) disp=([\d.]+)', t)
    if m:
        d['n'] = int(m.group(1))
        d['to'] = int(m.group(2))
        for k, g in zip(('R1', 'R2', 'R3', 'ibuf', 'disp'), m.groups()[2:]):
            d[k] = float(g)
    m = re.search(r'p50: R1=(\d+) R2=(\d+) R3=(\d+) ibuf=(\d+) disp=(\d+).*?'
                  r'f1_hold=(\d+) f3_pend=(\d+) f2stall=(\d+) noid@redir=(\d+) redir_pend=(\d+)'
                  r'.*?hold_misp=(\d+)', t, re.S)
    if m:
        for k, g in zip(('p50_R1', 'p50_R2', 'p50_R3', 'p50_ibuf', 'p50_disp',
                         'f1_hold', 'f3_pend', 'f2stall', 'noid', 'rpend', 'hold_misp'),
                        m.groups()):
            d[k] = int(g)
    m = re.search(r'hist ibuf=([\d,]+)', t)
    if m:
        h = [int(x) for x in m.group(1).split(',')]
        d['h_ibuf'] = h
        d['p90_ibuf'] = pct(h, 0.90)
    m = re.search(r'hist disp=([\d,]+)', t)
    if m:
        h = [int(x) for x in m.group(1).split(',')]
        d['p90_disp'] = pct(h, 0.90)
    m = re.search(r'\[fe3b\] robempty_by_since_redir: 0-4=(\d+) 5-8=(\d+) 9-16=(\d+) '
                  r'17-32=(\d+) >32=(\d+) nohist=(\d+)', t)
    if m:
        v = [int(x) for x in m.groups()]
        d['robempty'] = sum(v)
        d['rob_04'] = v[0]
    d['ledger_alarm'] = 1 if 'FTQ ledger' in t else 0
    # 告警口径（Main 2026-11-25）：四类形态一律算；再按 t=0 伪影 / 真实周期分列。
    pats = [r'^Error: "', r'Assertion failed', r'%Error-', r'FTQ ledger']
    hits = []
    for ln in t.splitlines():
        if any(re.search(p2, ln) for p2 in pats):
            hits.append(ln)
    d['alarm_total'] = len(hits)
    d['alarm_t0'] = sum(1 for ln in hits if 'time 0 ps' in ln or 'time 0 fs' in ln)
    d['alarm_real'] = d['alarm_total'] - d['alarm_t0']
    d['err_alarm'] = 1 if d['alarm_real'] > 0 else 0
    d['crc_ok'] = 1 if re.search(r'crcfinal\s*:\s*0xfcaf', t) else 0
    m = re.search(r'\[core\] PASS .*?cycles=(\d+)', t) or re.search(r'cycles=(\d+) retired=', t)
    if m:
        d['cycles'] = int(m.group(1))
    return d


def pct(h, q):
    n = sum(h)
    if not n:
        return None
    c = 0
    for i, v in enumerate(h):
        c += v
        if c >= q * n:
            return i
    return len(h) - 1


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    a, b = grab(sys.argv[1]), grab(sys.argv[2])
    rows = [('ledger_alarm', 'ledger_alarm'), ('alarm_total', 'alarm_total'),
            ('alarm[t=0]', 'alarm_t0'), ('alarm[real]', 'alarm_real'),
            ('err_alarm', 'err_alarm'), ('crc_ok', 'crc_ok'),
            ('cycles', 'cycles'), ('redirect n', 'n'), ('noid@redir', 'noid'),
            ('redir_pend', 'rpend'), ('R1', 'R1'), ('R2', 'R2'), ('R3', 'R3'),
            ('ibuf mean', 'ibuf'), ('ibuf p50', 'p50_ibuf'), ('ibuf p90', 'p90_ibuf'),
            ('disp mean', 'disp'), ('disp p50', 'p50_disp'), ('disp p90', 'p90_disp'),
            ('robempty', 'robempty'), ('robempty 0-4', 'rob_04')]
    print(f"{'metric':14s} {'A':>12s} {'B':>12s} {'delta':>12s}")
    for name, k in rows:
        va, vb = a.get(k), b.get(k)
        if va is None and vb is None:
            continue
        dl = f"{vb - va:+d}" if isinstance(va, int) and isinstance(vb, int) else (
            f"{vb - va:+.2f}" if isinstance(va, float) and isinstance(vb, float) else '—')
        print(f"{name:14s} {str(va):>12s} {str(vb):>12s} {dl:>12s}")
    ca, cb = a.get('cycles'), b.get('cycles')
    if ca and cb:
        pct_save = (ca - cb) * 100.0 / ca
        print(f"\ncycles 改善: {ca - cb:+d} 拍 ({pct_save:+.2f}%)  "
              f"[门槛: ≥1.00% / ≥{int(ca * 0.01)} 拍]  "
              f"{'PASS' if pct_save >= 1.0 else 'FAIL'}")
    # keep 判据（Main 2026-11-25 更新）：正确性 + i10 降 ≥1% + redir_pend 显著下降。
    # `noid@redir` 只作信息量指标（exec 拍 F1 上是错路径组，被 hold 无害）。
    ra, rb = a.get('rpend'), b.get('rpend')
    rp_ok = (ra is not None and rb is not None and (ra == 0 or rb < ra * 0.5))
    pct_ok = bool(ca and cb and (ca - cb) * 100.0 / ca >= 1.0)
    corr_ok = (b.get('ledger_alarm') == 0 and b.get('err_alarm') == 0 and b.get('crc_ok') == 1)
    print(f"\nkeep 判据: 正确性={corr_ok} && i10降≥1%={pct_ok} && redir_pend 显著降={rp_ok}"
          f" -> {'KEEP' if (corr_ok and pct_ok and rp_ok) else 'NOT-SATISFIED'}")
    if 'noid' in a and 'noid' in b:
        print(f"noid@redir: {a['noid']} -> {b['noid']} (信息量指标：exec 拍 F1 上是错路径组，不作判据)")
    if 'robempty' in a and 'robempty' in b:
        print(f"robempty: {a['robempty']} -> {b['robempty']} "
              f"({b['robempty'] - a['robempty']:+d}; 期望 −30k~−40k @i10)")
    return 0


if __name__ == '__main__':
    sys.exit(main())
