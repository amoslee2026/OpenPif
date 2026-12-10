"""vcdsig.py — 按信号名在时间窗内打印 VCD 取值时间线（绕开 id 别名）

用法：python3 utils/dbg/vcdsig.py <file.vcd> <名字子串> <t0_ns> <t1_ns>
  名字子串按 $var 名做包含匹配；同一个 net 的所有 id 都会打印（VCD 里一个 net
  可能有多个名字，vcdscan.py 只保留最后一个）。
"""
import sys, re
path=sys.argv[1]; name=sys.argv[2]; t0=int(float(sys.argv[3])*1000); t1=int(float(sys.argv[4])*1000)
scope=[]; ids={}; alias={}
for line in open(path):
    line=line.rstrip('\n')
    if line.startswith('$enddefinitions'): break
    if line.startswith('$scope'): scope.append(line.split()[2]); continue
    if line.startswith('$upscope'):
        if scope: scope.pop()
        continue
    if line.startswith('$var'):
        p=line.split()
        if len(p)>=5:
            full='.'.join(scope+[p[4]])
            ids.setdefault(p[4], []).append((p[3], full, p[2]))
for k,v in ids.items():
    if name in k:
        print("SIG", k, v[:6])
# trace all ids belonging to matching name
want={}
for k,v in ids.items():
    if name in k:
        for vid,full,w in v: want.setdefault(vid,(k,full,w))
print("ids:", [(vid, want[vid][1]) for vid in want][:8])
series={}
cur=0
for line in open(path):
    line=line.rstrip('\n')
    if not line or line[0] in '$': continue
    if line.startswith('#'):
        cur=int(line[1:]); continue
    if line[0] in 'bB':
        try: val,vid=line[1:].split()
        except ValueError: continue
    elif line[0] in '01xXzZ': val=line[0]; vid=line[1:]
    else: continue
    if vid in want and t0<=cur<=t1:
        series.setdefault(vid,[]).append((cur,val))
for vid,s in series.items():
    k,full,w=want[vid]
    out=[];last=None
    for t,v in s:
        if v!=last: out.append(f"{t/1000:.0f}ns={v}"); last=v
        if len(out)>50: out.append('...'); break
    print(f"{full} [w={w}]\n   ", " ".join(out))
