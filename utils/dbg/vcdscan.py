"""vcdscan.py — VCD 的 X 扫描器（4 态调试用）

做什么：扫一遍 VCD，找出**到仿真结束仍是 X/Z** 的信号，按模块分组统计，并把
  valid/ready/state/ptr/count 一类控制信号单独列出来（带首次变 X 的时刻）。
用法：python3 utils/dbg/vcdscan.py <file.vcd> [控制类正则]
注意：VCD 的 id 会别名（一个 net 多个 $var 名），本脚本用"最后声明者"；要按名字
  查被覆盖的别名请用 utils/dbg/vcdsig.py。
"""
import re, sys, collections
path=sys.argv[1]
f=open(path, 'r', errors='replace')
scope=[]
varmap={}   # id -> (path, width)
order=[]
cur_t=0
# parse
mode=0
last_x={}   # id -> (time, value)
x_start={}
final={}
for line in f:
    line=line.rstrip('\n')
    if mode==0:
        if line=='$end': 
            continue
        if line.startswith('$scope'):
            parts=line.split()
            scope.append(parts[2])
            continue
        if line.startswith('$upscope'):
            if scope: scope.pop()
            continue
        if line.startswith('$var'):
            # $var reg 1 ! name $end   (name may include [msb:lsb])
            parts=line.split()
            if len(parts)>=5:
                vid=parts[3]; name=parts[4]
                p='.'.join(scope+[name])
                varmap[vid]=(p,parts[2])
                order.append(vid)
            continue
        if line.startswith('$enddefinitions'):
            mode=1
            continue
        continue
    # data
    if line.startswith('#'):
        cur_t=int(line[1:])
        continue
    if line.startswith('$'):
        continue
    if line and line[0] in 'bB':
        try:
            val,vid=line[1:].split()
        except ValueError:
            continue
        final[vid]=val
        if ('x' in val.lower()) or ('z' in val.lower()):
            if vid not in x_start: x_start[vid]=cur_t
        else:
            x_start.pop(vid, None)
    elif line and line[0] in '01xXzZ':
        vid=line[1:]
        val=line[0]
        final[vid]=val
        if val.lower() in 'xz':
            if vid not in x_start: x_start[vid]=cur_t
        else:
            x_start.pop(vid, None)
print("total vars:", len(varmap), "final X:", len(x_start), "last t:", cur_t)
KEY=re.compile(r'(valid|ready|state|_en\b|en_|ptr|cnt|count|full|empty|head|tail|issue|fire|ack|busy|stall|flush|retire|grant|req|rsp|hit|miss|alloc|commit|free|q_|entry|lane|way|idx)', re.I)
rows=[]
for vid,t0 in x_start.items():
    p,w=varmap[vid]
    rows.append((t0,p,final.get(vid,''),w))
rows.sort()
print("=== X signals (start time ns):", len(rows))
# group by module prefix
by=collections.Counter()
for t0,p,v,w in rows:
    mod=p.rsplit('.',1)[0]
    by[mod]+=1
print("--- X count per module (top 40):")
for m,c in by.most_common(40): print(f"{c:5d} {m}")
print("--- control-like X signals (earliest 200):")
n=0
for t0,p,v,w in rows:
    if KEY.search(p):
        print(f"{t0/1000:8.1f}ns {p} = {v}")
        n+=1
        if n>=200: break
