# xthangs.py <hangs.xml> <trace start epoch> <hangs.log>: Instruments' potential
# hangs, each labelled with the scenario HangWatch was in at that time.
import sys, re, bisect
xml = open(sys.argv[1]).read(); t0 = float(sys.argv[2])
marks = []
for line in open(sys.argv[3], errors='replace'):
    f = line.rstrip('\n').split('\t')
    if f[0] == 'MARK' and len(f) > 2 and re.match(r'(begin|end) ', f[2]): marks.append((float(f[1]), f[2]))
    if f[0] == 'STALL': marks.append((float(f[3]) - int(f[1]) / 1000, None))
rows = re.findall(r'<start-time[^>]*>(\d+)</start-time><duration[^>]*>(\d+)</duration><hang-type[^>]*?(?:fmt="([^"]+)")?[^>]*?/?>', xml)
types = {}
out = []
for m in re.finditer(r'<row>(.*?)</row>', xml):
    r = m.group(1)
    st = int(re.search(r'<start-time[^>]*>(\d+)<', r).group(1)) / 1e9
    du = int(re.search(r'<duration[^>]*>(\d+)<', r).group(1)) / 1e6
    ht = re.search(r'<hang-type id="(\d+)" fmt="([^"]+)"', r)
    if ht: types[ht.group(1)] = ht.group(2); kind = ht.group(2)
    else: kind = types.get(re.search(r'<hang-type ref="(\d+)"', r).group(1), '?')
    t = t0 + st
    label = 'pre-scenarios'
    for mt, mk in marks:
        if mk and mt <= t: label = mk.replace('begin ', 'in ').replace('end ', 'after ').split(' after ')[0] if mk.startswith('begin') else 'between'
    out.append((du, label, kind, st))
for du, label, kind, st in out: print(f"{st:8.1f}s  {du:7.0f} ms  {kind:<24} {label}")
print('total', len(out), 'max', max([o[0] for o in out] or [0]))
