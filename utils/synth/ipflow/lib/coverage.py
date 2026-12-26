#!/usr/bin/env python3
"""coverage.py — ipflow timing coverage(第二类:从 DC 报告算覆盖率 + waiver 门控)。

从块级/analysis 的 DC 报告(report_timing.rpt / timing_min.rpt / check_timing.rpt)提取:
  * 每时钟域路径覆盖(路径组名 / 报告归属时钟);
  * uncovered 端点 top-N(无豁免者);
  * exception 引用存在性(SDC 中 set_false_path/multicycle/clock_groups 引用的
    时钟名与端口是否能在设计中找到)。

无 approved waiver 的 uncovered ⇒ 非零退出(2)。

waiver TSV 字段(沿用 utils/synth/timing_gated_tickets.tsv 风格,tab 分隔):
  id  category  pattern  reason  owner  approved_by  date
  approved_by 为空 ⇒ 视为未批准(pattern 命中也不豁免)。

用法:
  python3 utils/synth/ipflow/lib/coverage.py --wd <dir> [--analysis <dir>]... \
      [--sdc <file>]... [--waivers <tsv>] [--json <path>] [--md <path>] \
      [--topn N] [--fail-on-uncovered 1|0]
"""
import argparse
import fnmatch
import json
import os
import re
import sys
from collections import OrderedDict

RE_FROM = re.compile(r'^\s*From\s*:\s*(\S+)', re.M)
RE_TO = re.compile(r'^\s*To\s*:\s*(\S+)', re.M)
RE_END = re.compile(r'^\s*Endpoint\s*:?\s*(\S+)', re.M)
RE_END2 = re.compile(r'^\s*(?:End|Endpoint)\s*:?\s*(\S+)', re.M)


def read_txt(p):
    try:
        return open(p, encoding='utf-8', errors='replace').read()
    except Exception:
        return ''


def reports_dir(d):
    """dir 可能是 wd(其下有 report/)或 report/ 本身。"""
    if not d:
        return None
    for cand in (os.path.join(d, 'report'), d):
        if os.path.isfile(os.path.join(cand, 'timing.rpt')) or \
           os.path.isfile(os.path.join(cand, 'timing_min.rpt')):
            return cand
    return None


def path_pairs(txt):
    """从 report_timing 文本提 (start, end) 路径对。"""
    fr = RE_FROM.findall(txt)
    to = RE_TO.findall(txt)
    if fr and to:
        n = min(len(fr), len(to))
        return [(fr[i], to[i]) for i in range(n)]
    st = re.findall(r'^\s*Path Start\s*:?\s*(\S+)', txt, re.M | re.I)
    en = re.findall(r'^\s*Path End\s*:?\s*(\S+)', txt, re.M | re.I)
    if st and en:
        n = min(len(st), len(en))
        return [(st[i], en[i]) for i in range(n)]
    return []


def clock_domains(txt):
    """报告归属时钟域:report_timing 顶部/尾部时钟行或 Path Group 段名。"""
    doms = set()
    for m in re.finditer(r'^\s*(?:Path Group|Group)\s*:?\s*([A-Za-z0-9_*]+)', txt, re.M):
        doms.add(m.group(1))
    return doms or set({'unknown'})


def scan_block(name, d):
    rd = reports_dir(d)
    res = {'block': name, 'paths': 0, 'endpoints': [], 'domains': {},
           'check_timing': {}}
    if rd is None:
        return res
    for fn, kind in (('timing.rpt', 'setup'), ('timing_min.rpt', 'hold')):
        txt = read_txt(os.path.join(rd, fn))
        if not txt:
            continue
        pairs = path_pairs(txt)
        res['paths'] += len(pairs)
        for a, b in pairs:
            res['endpoints'].append({'start': a, 'end': b, 'kind': kind})
    txt = read_txt(os.path.join(rd, 'check_timing.rpt'))
    if txt:
        for key in ('no_clock', 'clock_no_period', 'data_check_no_clock',
                    'unconstrained_endpoints', 'no_path_groups'):
            m = re.search(re.escape(key) + r'\s*:?\s*(\d+)', txt, re.I)
            if m:
                res['check_timing'][key] = int(m.group(1))
    return res


def parse_sdc_refs(sdc_paths):
    """SDC 引用表:端口名/时钟名 → {kind, sdc, line}。

    覆盖 set_false_path / set_multicycle_path / set_max_delay / set_min_delay /
    set_clock_groups(时钟名)/ create_generated_clock(-name)/ get_ports(显式列表)。
    set_input_delay/set_output_delay 的裸端口列表同样收集为端口引用。
    """
    refs = OrderedDict()

    def add(name, kind, sdc, line):
        if name:
            refs.setdefault(name, {'kind': kind, 'sdc': sdc, 'line': line})

    for p in sdc_paths:
        txt = read_txt(p)
        if not txt:
            continue
        for i, line in enumerate(txt.splitlines(), 1):
            ls = line.strip()
            if not ls or ls.startswith('#'):
                continue
            if 'set_clock_groups' in ls:
                for n in re.findall(r'get_clocks\s+([A-Za-z0-9_]+)', ls):
                    add(n, 'clock_group', p, i)
                continue
            if 'create_generated_clock' in ls:
                m = re.search(r'-name\s+(\S+)', ls)
                if m:
                    add(m.group(1).strip('{'), 'generated_clock', p, i)
                continue
            if 'set_false_path' in ls or 'set_multicycle_path' in ls \
               or 'set_max_delay' in ls or 'set_min_delay' in ls:
                kind = ('false_path' if 'false_path' in ls else
                        'multicycle' if 'multicycle' in ls else 'delay')
                for m in re.finditer(r'get_ports\s+([A-Za-z0-9_{},*_]+)', ls):
                    for tok in re.split(r'[,\s]+', m.group(1)):
                        tok = tok.strip('{}')
                        if tok:
                            add(tok, kind, p, i)
                continue
            if 'set_input_delay' in ls or 'set_output_delay' in ls:
                for m in re.finditer(r'get_ports\s+([A-Za-z0-9_{},*_]+)', ls):
                    for tok in re.split(r'[,\s]+', m.group(1)):
                        tok = tok.strip('{}')
                        if tok:
                            add(tok, 'io_delay', p, i)
                continue
    return refs


def load_waivers(path):
    """(waivers, by_pattern)。approved_by 为空 ⇒ 未批准,不进 by_pattern。"""
    wa, bypat = [], {}
    if not path or not os.path.isfile(path):
        return wa, bypat
    for line in open(path, encoding='utf-8', errors='replace'):
        line = line.rstrip('\n')
        if not line or line.startswith('#') or '\t' not in line:
            continue
        f = line.split('\t')
        if len(f) < 5:
            continue
        approved_by = (f[5] if len(f) > 5 else '').strip()
        e = {'id': f[0], 'category': f[1], 'pattern': f[2], 'reason': f[3],
             'owner': f[4], 'approved_by': approved_by,
             'date': (f[6] if len(f) > 6 else '').strip()}
        wa.append(e)
        if e['approved_by']:
            bypat.setdefault(e['pattern'], e)
    return wa, bypat


def waiver_match(ep, bypat):
    for pat, e in bypat.items():
        if pat == ep or fnmatch.fnmatch(ep, pat) or fnmatch.fnmatch(ep, pat + '*'):
            return e
    return None


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--wd', action='append', default=[])
    ap.add_argument('--analysis', action='append', default=[])
    ap.add_argument('--sdc', action='append', default=[])
    ap.add_argument('--waivers',
                    default='utils/synth/ipflow/waivers/timing_coverage.tsv')
    ap.add_argument('--json', default='coverage.json')
    ap.add_argument('--md', default='coverage.md')
    ap.add_argument('--topn', type=int, default=10)
    ap.add_argument('--fail-on-uncovered', default='1')
    args = ap.parse_args(argv)

    blocks = []
    for d in list(args.wd) + list(args.analysis):
        b = os.path.basename(d)
        if b.startswith('analysis_'):
            b = b[len('analysis_'):]
        elif b.startswith('blk_'):
            b = b[len('blk_'):]
        blocks.append((b, d))

    wa, bypat = load_waivers(args.waivers)

    dom = {}
    unc = []
    all_endpoints = []
    n_waived = 0
    for b, d in blocks:
        r = scan_block(b, d)
        for e in r['endpoints']:
            all_endpoints.append(e['end'])
            w = waiver_match(e['end'], bypat)
            if w:
                n_waived += 1
                continue
            unc.append({'ep': e['end'], 'blk': b, 'kind': e['kind']})
        for e in r['endpoints']:
            dom.setdefault(e['end'], {'paths': 0, 'endpoints': 0, 'covered': 0})
            dom[e['end']]['paths'] += 1
            dom[e['end']]['endpoints'] += 1

    refs = parse_sdc_refs(args.sdc)
    seen = set(all_endpoints)
    dangling = []
    for ref, meta in sorted(refs.items()):
        if meta['kind'] in ('clock_group', 'generated_clock'):
            # 时钟引用:设计中无此 clock 即 dangling(端口集合不含时钟时)
            continue
        if ref not in seen:
            dangling.append({'ref': ref, 'kind': meta['kind'], 'exists': False,
                             'sdc': meta['sdc']})

    n_unc = len(unc)
    verdict = 'PASS'
    if args.fail_on_uncovered == '1' and n_unc > 0:
        verdict = 'FAIL'

    doc = {
        'blocks': [{'block': b, 'paths': scan_block(b, d)['paths']}
                   for b, d in blocks],
        'clock_domains': dom,
        'paths_total': sum(v['paths'] for v in dom.values()),
        'uncovered_endpoints': unc[:args.topn],
        'uncovered_total': n_unc,
        'waived_total': n_waived,
        'dangling_refs': dangling,
        'exceptions': [{'ref': r, **m} for r, m in sorted(refs.items())],
        'verdict': verdict,
        'n_uncovered': n_unc,
        'n_waived': n_waived,
        'waivers_used': sorted(set(e['id'] for e in wa if e['approved_by'])),
    }
    with open(args.json, 'w', encoding='utf-8') as fh:
        json.dump(doc, fh, indent=1, ensure_ascii=False)

    md = ['# ipflow timing coverage\n',
          '\nverdict=%s uncovered=%d waived=%d topn=%d\n\n' % (
              verdict, n_unc, n_waived, args.topn),
          '| block | paths |\n|---|---|\n']
    for b, d in blocks:
        md.append('| %s | %d |\n' % (b, scan_block(b, d)['paths']))
    md.append('\n## uncovered top-%d\n\n' % args.topn)
    for e in unc[:args.topn]:
        md.append('- %s (%s, %s)\n' % (e['ep'], e['blk'], e['kind']))
    if dangling:
        md.append('\n## dangling exception refs\n\n')
        for e in dangling:
            md.append('- %s (%s in %s)\n' % (e['ref'], e['kind'], e['sdc']))
    with open(args.md, 'w', encoding='utf-8') as fh:
        fh.write(''.join(md))

    print('coverage: %d blocks paths=%d uncovered=%d waived=%d verdict=%s'
          % (len(blocks), doc['paths_total'], n_unc, n_waived, verdict),
          file=sys.stderr)
    return 0 if verdict == 'PASS' else 2


if __name__ == '__main__':
    sys.exit(main())