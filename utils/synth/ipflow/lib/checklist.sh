# lib/checklist.sh — ipflow signoff checklist 执行器:读 signoff_checklist.tsv,
# 对 auto 行跑 check_cmd(在 $OUT 下求值,带 timeout),对 manual 行查 approved_by,
# 输出 checklist.json / checklist.md;auto FAIL ⇒ 非零退出(3),manual 未批准 ⇒ 记录。
# 单独执行(与 checklist.sh 同语义的子命令式用法亦可):
#   bash utils/synth/ipflow/lib/checklist.sh <tsv> <out-dir> <stage> <if-dir>
# 由 ip_synth.sh source 时以函数 ip_checklist_run 提供;直接执行走底部 main。
#
# check_cmd 宏(bash -c 在 $OUT 下求值):
#   ${OUT} 产物根  ${STAGE} 当前 stage  ${BLOCKS} 块清单文件行
#   ${FIRST_WD} 第一个 submit 块工作目录(无则空)
# 宏来源:调用方在 $OUT 写 plan_rows.txt(每行 "blk:top<TAB>act",ip_synth 落盘)。
#
# 约束:
#   * 每条 auto 行必须在 lib/checks/ 下有同名可执行文件(无 orphan;orphan ⇒ FAIL)。
#   * manual 行 approved_by 为空 ⇒ MANUAL-UNAPPROVED(计入 auto_fail)。

# standalone fallback: allow direct execution without env.sh providing log()
command -v log >/dev/null 2>&1 || log(){ printf '[ipflow] %s\n' "$*"; }

ip_checklist_run(){
  local tsv="$IF_DIR/signoff_checklist.tsv"
  [ -f "$tsv" ] || { log "checklist tsv missing: $tsv"; return 1; }
  checklist_run "$tsv" "$OUT" "$STAGE" "$IF_DIR"
}

checklist_run(){ # <tsv> <out> <stage> <ifdir>
  python3 - "$1" "$2" "$3" "$4" <<'PY'
import json, os, re, subprocess, sys

tsv, out, stage, ifdir = sys.argv[1:5]
checksdir = os.path.join(ifdir, 'lib', 'checks')
if not os.path.isdir(checksdir):
    checksdir = os.path.join(ifdir, 'checks')

def macro_env():
    e = dict(os.environ)
    e['OUT'] = out
    e['STAGE'] = stage
    return e

# ---- 读 plan_rows(块清单)-------------------------------------------------------
blocks = []
first_wd = ''
try:
    for line in open(os.path.join(out, 'plan_rows.txt'), encoding='utf-8'):
        b, _, act = line.strip().partition('\t')
        if b:
            blocks.append(b)
            if act == 'submit' and not first_wd:
                first_wd = os.path.join(out, 'blocks', 'blk_%s' % b.split(':')[0])
except Exception:
    pass

macro = {'OUT': out, 'STAGE': stage, 'BLOCKS': ' '.join(blocks),
         'FIRST_WD': first_wd}

rows = []
orphans = []
n_auto_pass = n_auto_fail = n_manual = 0

for line in open(tsv, encoding='utf-8'):
    line = line.rstrip('\n')
    if not line or line.startswith('#') or '\t' not in line:
        continue
    if line.startswith('id\t'):
        continue
    f = line.split('\t')
    if len(f) < 6:
        continue
    cid, cat, cmd, crit, owner, kind = f[0], f[1], f[2], f[3], f[4], f[5]
    approved_by = (f[6] if len(f) > 6 else '').strip()
    if kind not in ('auto', 'manual'):
        kind = 'auto'
    entry = {'id': cid, 'category': cat, 'cmd': cmd, 'criteria': crit,
             'owner': owner, 'kind': kind, 'approved_by': approved_by,
             'status': '', 'detail': ''}
    c = cmd
    for k, v in macro.items():
        c = c.replace('${%s}' % k, v)
    if kind == 'manual':
        entry['status'] = 'MANUAL-OK' if approved_by else 'MANUAL-UNAPPROVED'
        entry['detail'] = approved_by or 'no Approved-by'
        if approved_by:
            n_manual += 1
        else:
            n_auto_fail += 1
        rows.append(entry)
        continue
    exe = os.path.join(checksdir, cid)
    if not os.path.isfile(exe):
        orphans.append(cid)
        entry['status'] = 'FAIL'
        entry['detail'] = 'orphan: no checks/%s' % cid
        n_auto_fail += 1
        rows.append(entry)
        continue
    try:
        p = subprocess.run(['bash', '-c', c], cwd=out, env=macro_env(),
                           capture_output=True, text=True, timeout=120)
        rc = p.returncode
        detail = (p.stdout + p.stderr).strip()[:400]
    except subprocess.TimeoutExpired:
        rc, detail = 1, 'timeout 120s'
    except Exception as e:
        rc, detail = 1, str(e)[:200]
    entry['status'] = 'PASS' if rc == 0 else 'FAIL'
    entry['detail'] = detail or ''
    if rc == 0:
        n_auto_pass += 1
    else:
        n_auto_fail += 1
    rows.append(entry)
doc = {'stage': stage, 'checks': rows, 'orphan_ids': orphans,
       'auto_pass': n_auto_pass, 'auto_fail': n_auto_fail, 'manual': n_manual,
       'verdict': 'PASS' if (n_auto_fail == 0 and not orphans) else 'FAIL'}
with open(os.path.join(out, 'checklist.json'), 'w') as fh:
    json.dump(doc, fh, indent=1, ensure_ascii=False)

md = ['# ipflow signoff checklist (%s)\n' % stage,
      '\nverdict=%s auto_pass=%d auto_fail=%d manual=%d orphans=%d\n\n' % (
          doc['verdict'], n_auto_pass, n_auto_fail, n_manual, len(orphans)),
      '| id | cat | kind | status | owner | detail |\n|---|---|---|---|---|---|\n']
for r in rows:
    md.append('| %s | %s | %s | %s | %s | %s |\n' % (
        r['id'], r['category'], r['kind'], r['status'], r['owner'],
        r['detail'].replace('|', '/').replace('\n', ' ')[:120]))
open(os.path.join(out, 'checklist.md'), 'w').write(''.join(md))

print('checklist: %d checks pass=%d fail=%d manual=%d orphans=%d verdict=%s'
      % (len(rows), n_auto_pass, n_auto_fail, n_manual, len(orphans), doc['verdict']),
      file=sys.stderr)
sys.exit(0 if doc['verdict'] == 'PASS' else 3)
PY
}
# ---- 直接执行(bash checklist.sh [run] <tsv> <out> <stage> <ifdir>)-------------
# 仅在直接执行时生效(非 source):BASH_SOURCE 与 $0 相同。
if [ "${BASH_SOURCE[0]:-$0}" = "$0" ] && [ "${1:-}" != "" ]; then
  if [ "${1:-}" = "run" ]; then shift; fi
  if [ $# -ge 4 ]; then
    checklist_run "$1" "$2" "$3" "$4"
    exit $?
  fi
  log "usage: checklist.sh [run] <tsv> <out-dir> <stage> <if-dir>"
  exit 2
fi