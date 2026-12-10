# =============================================================================
# lib/report.sh — 产物解析(dc_qor.json / run.log / report/*.rpt)+ 汇总渲染
# 由 ip_synth.sh source;依赖 env.sh/plan.sh 的原语与 OUT/STAGE/JOBS 等运行参数。
#
# 每个解析器输出单行 JSON(与 lib/plan.sh 的 state 机协作),不做任何写盘之外的
# 副作用;渲染器只读 summary.tsv,不触碰远端。
# =============================================================================

# ---- 解析单块产物(wd 路径 [+ 可选指纹 tag])----------------------------------
# 输出:单行 JSON:{wd, rc, wns_ns, tns_ns, viol, area_um2, cells, levels,
#                  compile_wall_s, ddc, synv, reports, qor_valid, fingerprint_tag}
parse_block(){
  local wdp=$1 tag=${2:-}
  python3 - "$wdp" "$tag" <<'PY'
import json, os, re, sys

wd, tag = sys.argv[1], sys.argv[2]
def rd(p):
    try:
        return open(p, encoding='utf-8', errors='replace').read()
    except Exception:
        return ''
def jload(p):
    try:
        return json.load(open(p, encoding='utf-8'))
    except Exception:
        return {}

q = jload(os.path.join(wd, 'dc_qor.json'))
log = rd(os.path.join(wd, 'run.log'))
rc = None
m = re.findall(r'^RC=(\d+)\s*$', log, re.M)
if m:
    rc = int(m[-1])

# qor.rpt 是 WNS/TNS/viol 的权威源(publish 亦如此;timing.rpt 只有 top-20 路径)
rep = ''
for r in ('qor.rpt', 'timing.rpt', 'timing_min.rpt', 'area.rpt',
          'area_hier.rpt', 'check_timing.rpt',
          'area_precompile.rpt', 'timing_precompile.rpt',
          'area_hier_precompile.rpt'):
    rep += rd(os.path.join(wd, 'report', r))
if not rep:
    rep = log
all_txt = log + '\n' + rep

wns = tns = viol = None
if q.get('wns_ns') is not None:
    wns, tns, viol = q.get('wns_ns'), q.get('tns_ns'), q.get('viol')
else:
    # 真值源 report/qor.rpt 的实际行(V-2023.12):
    #   Critical Path Slack:        -0.0505
    #   Total Negative Slack:     -139.9044
    #   No. of Violating Paths:   5481.0000
    #   Design  WNS: 0.0505  TNS: 139.9044  Number of Violating Paths: 5481
    m = re.search(r'Critical\s+Path\s+Slack:?\s+(-?[0-9.]+)', rep)
    if m:
        wns = float(m.group(1))
    m = re.search(r'^\s*Total\s+Negative\s+Slack\s*:?\s+(-?[0-9.]+)', rep, re.M)
    if m:
        tns = float(m.group(1))
    m = re.search(r'^\s*No\.?\s+of\s+Violating\s+Paths\s*:?\s+(-?[0-9.]+)', rep, re.M)
    if m:
        viol = int(float(m.group(1)))
    if viol is None:
        m = re.search(r'Number of Violating Paths:\s+([0-9]+)', rep)
        if m:
            viol = int(m.group(1))
    if wns is None:
        m = re.search(r'slack \((?:VIOLATED|MET)[^)]*\)\s+(-?[0-9.]+)', rep)
        if m:
            wns = float(m.group(1))
    if viol is None:
        m = re.search(r'Design\s+\(Hold\)?\s+WNS:\s*(-?[0-9.]+)\s+TNS:\s*(-?[0-9.]+)\s+Number of Violating Paths:\s+([0-9]+)', rep)
        if m:
            if wns is None:
                wns = float(m.group(1))
            if tns is None:
                tns = float(m.group(2))
            viol = int(m.group(3))
    if viol is None:
        viol = len(re.findall(r'^Path Group:', rep, re.M))

def _f(name):
    m = re.search(re.escape(name) + r':\s+(-?[0-9.]+)', all_txt)
    return float(m.group(1)) if m else None
area = q.get('area_um2') if q.get('area_um2') is not None else _f('Total cell area')
cells = q.get('cells') if q.get('cells') is not None else _f('Number of cells')
if area is None:
    area = 0.0
if cells is None:
    cells = 0
wns_ns = q.get('wns_ns') if q.get('wns_ns') is not None else (
    wns if wns is not None else 0.0)
levels = 0
m = re.search(r'Levels of Logic\s*:\s+(\d+)', all_txt)
if m:
    levels = int(m.group(1))
wall = 0.0
for pat in (r'compile_wall_s"?\s*[:=]\s*([0-9.]+)', r'Wall\s*=\s*([0-9.]+)'):
    m = re.search(pat, log + '\n' + rd(os.path.join(wd, 'report', 'qor.rpt')))
    if m:
        wall = float(m.group(1))
        break

netdir = os.path.join(wd, 'netlist')
ddc = synv = None
if os.path.isdir(netdir):
    for f in sorted(os.listdir(netdir)):
        if f.endswith('.ddc'):
            ddc = f
        elif f.endswith('.syn.v'):
            synv = f
reports = []
repdir = os.path.join(wd, 'report')
if os.path.isdir(repdir):
    reports = sorted(os.listdir(repdir))

rec = {
    'wd': os.path.basename(wd),
    'rc': rc,
    'wns_ns': wns_ns, 'tns_ns': tns, 'viol': viol,
    'area_um2': area, 'cells': cells, 'levels': levels,
    'compile_wall_s': wall,
    'qor_valid': bool(q.get('valid', False)),
    'ddc': ddc, 'synv': synv, 'reports': reports,
    'fingerprint_tag': tag,
}
print(json.dumps(rec, ensure_ascii=False))
PY
}

# ---- 解析 analysis 阶段(early tcl 报告集)------------------------------------
parse_analysis(){
  local d=$OUT/analysis/${1:?}
  python3 - "$d" <<'PY'
import json, os, re, sys
d = sys.argv[1]
def rd(p):
    try:
        return open(p, encoding='utf-8', errors='replace').read()
    except Exception:
        return ''
txt = rd(os.path.join(d, 'run.log'))
rc = None
m = re.findall(r'^RC=(\d+)\s*$', txt, re.M)
if m:
    rc = int(m[-1])
for r in ('timing.rpt', 'timing_min.rpt', 'area.rpt', 'area_hier.rpt',
          'check_timing.rpt', 'qor.rpt'):
    txt += '\n' + rd(os.path.join(d, 'report', r))
wns = tns = viol = None
m = re.search(r'Critical\s+Path\s+Slack:?\s+(-?[0-9.]+)', txt)
if m:
    wns = float(m.group(1))
m = re.search(r'^\s*Total\s+Negative\s+Slack\s*:?\s+(-?[0-9.]+)', txt, re.M)
if m:
    tns = float(m.group(1))
m = re.search(r'^\s*No\.?\s+of\s+Violating\s+Paths\s*:?\s+(-?[0-9.]+)', txt, re.M)
if m:
    viol = int(float(m.group(1)))
if wns is None:
    m = re.search(r'slack \((?:VIOLATED|MET)[^)]*\)\s+(-?[0-9.]+)', txt)
    if m:
        wns = float(m.group(1))
if viol is None:
    viol = len(re.findall(r'^Path Group:', txt, re.M))
area = cells = 0
m = re.search(r'Total cell area:\s+([0-9.]+)', txt)
if m:
    area = float(m.group(1))
m = re.search(r'Number of cells:\s+([0-9]+)', txt)
if m:
    cells = int(m.group(1))
levels = 0
m = re.search(r'Levels of Logic\s*:\s+(\d+)', txt)
if m:
    levels = int(m.group(1))
repdir = os.path.join(d, 'report')
reports = sorted(os.listdir(repdir)) if os.path.isdir(repdir) else []
print(json.dumps({'wd': os.path.basename(d), 'rc': rc,
                  'wns_ns': wns, 'tns_ns': tns, 'viol': viol,
                  'area_um2': area, 'cells': cells, 'levels': levels,
                  'reports': reports}, ensure_ascii=False))
PY
}

# ---- verdict 判定(stdin: rec JSON;argv: stage quality)-----------------------
# trial   : RC=0 + 有面积/单元 ⇒ SYNTHESIZABLE,否则 FAIL;grade 恒为 trial
# analysis: 不改网表 ⇒ ANALYZED/FAIL
# signoff : qor_valid + WNS>=0 ⇒ MET;qor_valid + WNS<0 ⇒ FAIL;qor 无效但 RC=0 ⇒ WEAK
render_verdict(){ # argv: <stage> <quality> <rec json 单行>
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys
stage, quality, rec = sys.argv[1:4]
rec = json.loads(rec) if rec else {}
w = rec.get('wns_ns')
rc_ok = rec.get('rc') in (0, None)
v, g = '', quality
if stage == 'trial':
    v = 'SYNTHESIZABLE' if (rc_ok and rec.get('area_um2', 0) > 0
                            and rec.get('cells', 0) > 0) else 'FAIL'
elif stage == 'analysis':
    v = 'ANALYZED' if rc_ok else 'FAIL'
else:  # signoff
    if rc_ok and rec.get('qor_valid') and (w is None or w >= 0):
        v = 'MET'
    elif rc_ok and rec.get('qor_valid') and w is not None and w < 0:
        v = 'FAIL'
    elif rc_ok:
        v = 'WEAK'
    else:
        v = 'FAIL'
if stage == 'signoff' and v in ('MET', 'WEAK'):
    g = 'signoff'
print(json.dumps({'verdict': v, 'quality': g}))
PY
}

# ---- 汇总渲染(summary.tsv → summary.json + summary.md)----------------------
render_summary(){
  local tsv=$OUT/summary.tsv
  python3 - "$tsv" "$OUT" "$STAGE" "$EFFORT_Q" "$PERIOD" <<'PY'
import json, os, sys
tsv, out, stage, effort, period = sys.argv[1:6]
rows = []
if os.path.isfile(tsv):
    for line in open(tsv, encoding='utf-8'):
        if line.strip():
            rows.append(json.loads(line))
rows.sort(key=lambda r: r['block'])
json.dump({'stage': stage, 'effort': effort, 'period_ns': float(period),
           'rows': rows}, open(os.path.join(out, 'summary.json'), 'w'),
          indent=1)
md = ['# ipflow summary (%s)\n' % stage,
      '\nperiod=%s effort=%s\n\n' % (period, effort),
      '| block | stage | verdict | grade | WNS(ns) | TNS | viol '
      '| area(um2) | cells | wall(s) |\n',
      '|---|---|---|---|---|---|---|---|---|---|\n']
for r in rows:
    w = r.get('wns_ns')
    md.append('| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' % (
        r['block'], r.get('stage', stage), r.get('verdict', '?'),
        r.get('quality_grade', ''),
        ('%.4f' % w if w is not None else '-'),
        ('%.4f' % r['tns_ns'] if r.get('tns_ns') is not None else '-'),
        r.get('viol', '-'),
        ('%.1f' % r['area_um2'] if r.get('area_um2') is not None else '-'),
        r.get('cells', '-'),
        '%.0f' % r.get('wall_s', 0),
    ))
open(os.path.join(out, 'summary.md'), 'w', encoding='utf-8').write(
    ''.join(md))
print('summary: %d rows -> summary.json / summary.md' % len(rows))
PY
}