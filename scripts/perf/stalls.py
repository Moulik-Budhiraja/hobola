# stalls.py <hangs.log> [--detail]: every stall with its label and the app
# functions it spent most samples in, then per-label totals.
import sys, re, collections
path = sys.argv[1]; detail = '--detail' in sys.argv
skip = re.compile(r'Entry\.main|`main$|PerfRun|DebugAudioFeed|HangWatch|reabstraction thunk|partial apply forwarder|protocol witness')
stalls = []; cur = None; mode = None
for line in open(path, errors='replace'):
    line = line.rstrip('\n')
    if line.startswith('STALL\t'):
        f = line.split('\t'); cur = {'ms': int(f[1]), 'label': f[2], 't': float(f[3]), 'n': int(f[4].split()[0]), 'app': [], 'leaf': [], 'harness': 0, 'display': False, 'ui': False}; stalls.append(cur); mode = None
    elif line.startswith('  app functions'): mode = 'app'
    elif line.startswith('  innermost'): mode = 'leaf'
    elif line.startswith('  heaviest'): mode = 'heavy'
    elif cur and line.startswith('    ') and mode == 'heavy':
        if 'NSCGSDisplayConfiguration' in line: cur['display'] = True
        if re.search(r'setContentViewController|NSHostingView|updateNSView', line): cur['ui'] = True
    elif cur and line.startswith('    ') and mode in ('app', 'leaf'):
        n, name = line.strip().split('\t', 1)
        if mode == 'app' and 'PerfRun' in name: cur['harness'] = max(cur['harness'], int(n))
        if mode == 'app' and re.search(r'updateNSView|makeNSView|body\.getter', name): cur['ui'] = True
        if mode == 'app' and not skip.search(name):
            name = re.sub(r'^Hobola`', '', name)
            name = re.sub(r'function signature specialization <[^>]*> of |generic specialization <[^>]*> of |merged |\(\d+\) suspend resume partial function for |closure #\d+ .*? in ', '', name)
            cur['app'].append((int(n), name[:110]))
        elif mode == 'leaf':
            cur['leaf'].append((int(n), name[:90]))
    elif not line: mode = None
by = collections.OrderedDict()
# The test driver's own work, such as counting lines. Opening the stand-in
# panel goes through the driver too, but building the panel is the app's.
harness = [s for s in stalls if s['n'] and s['harness'] * 2 >= s['n'] and not s['ui']]
stalls = [s for s in stalls if s not in harness]
# Display reconfiguration notices from the window server with no app code
# under them: the agent's virtual display, not the app.
display = [s for s in stalls if s['display'] and not s['app']]
stalls = [s for s in stalls if s not in display]
for s in harness: print(f"{s['ms']:6d} ms  {s['label']:<28} (harness: test driver code, excluded)")
for s in display: print(f"{s['ms']:6d} ms  {s['label']:<28} (system: display reconfiguration notice, no app code, excluded)")
for s in stalls:
    top = '; '.join(f"{n} {a}" for n, a in s['app'][:3]) or ('leaf: ' + '; '.join(f"{n} {a}" for n, a in s['leaf'][:2]))
    print(f"{s['ms']:6d} ms  {s['label']:<28} {top}")
    b = by.setdefault(s['label'], [0, 0, 0]); b[0] += 1; b[1] += s['ms']; b[2] = max(b[2], s['ms'])
print('\nlabel                          stalls  total ms  max ms')
for k, (n, t, m) in by.items(): print(f"{k:<30} {n:6d} {t:9d} {m:7d}")
