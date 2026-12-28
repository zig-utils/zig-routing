# budget.py: matrices with several budgets for the collecting search, on one graph
import json, os, random, re, subprocess, sys, time, urllib.request
C = [(55.68,12.57),(56.16,10.20),(55.40,10.40),(57.05,9.92)]
def near(c, r): return (c[0]+random.uniform(-r, r), c[1]+random.uniform(-r, r))
def loc(p): return {'lat': round(p[0], 5), 'lon': round(p[1], 5)}
def ask(path, body):
    q = urllib.request.Request('http://127.0.0.1:8002/'+path, json.dumps(body).encode(), {'Content-Type': 'application/json'}); t = time.time()
    try: r = json.loads(urllib.request.urlopen(q, timeout=300).read())
    except urllib.error.HTTPError as e: r = {'error': e.read()[:100].decode()}
    return (time.time()-t)*1000, r
random.seed(5); sets = {}
for name, size, r, mode, n in (('urban 50 car', 50, .05, 'auto', 12), ('urban 50 foot', 50, .03, 'pedestrian', 12), ('town 25 car', 25, .15, 'auto', 24), ('region 100 car', 100, .3, 'auto', 3), ('urban 1x50 car', 50, .05, 'auto', 4)):
    sets[name] = []
    for i in range(n):
        c = C[i % 4]; s = [loc(near(c, r)) for _ in range(1 if '1x' in name else size)]; t = [loc(near(c, r)) for _ in range(size)]
        sets[name].append({'sources': s, 'targets': t, 'costing': mode})
base = {}
for labels in ('0,0', '64,256', '128,1024', '256,1024', '512,2048'):
    log = open('../budget.log', 'w'); p = subprocess.Popen(['zr', '--config', 'c.json', 'serve', '--threads', '4'], stderr=log, stdout=log, env=dict(os.environ, ZR_LABELS=labels))
    for _ in range(300):
        try: urllib.request.urlopen('http://127.0.0.1:8002/status', timeout=2); break
        except Exception: time.sleep(.5)
    time.sleep(12)
    for name, bodies in sets.items():
        ask('sources_to_targets', bodies[0]); log.flush(); before = os.path.getsize('../budget.log'); times, cells = [], []
        for b in bodies:
            ms, r = ask('sources_to_targets', b); times.append(ms); cells += [(x['time'], x['distance']) for row in r.get('sources_to_targets', []) for x in row] or [str(r)[:80]]
        text = open('../budget.log').read()[before:]
        col = [tuple(map(int, m)) for m in re.findall(r'collect labels (\d+) found (\d+) of (\d+)', text)]; one = sorted(int(m) for m in re.findall(r'single labels (\d+)', text))
        diff = sum(a != b for a, b in zip(base.setdefault(name, cells), cells))
        [print('error', c, flush=True) for c in cells[:1] if isinstance(c, str)]
        print(f"{labels:>9} {name}: {sorted(times)[len(times)//2]:.0f} ms (max {max(times):.0f}), cells {len(cells)} other than without {diff}; collected {sum(c[1] for c in col)} of {sum(c[2] for c in col)} with {sum(c[0] for c in col)//max(1,len(col))} labels a search; singles p50 {one[len(one)//2] if one else 0} p90 {one[len(one)*9//10] if one else 0} mean {sum(one)//max(1,len(one))}", flush=True)
    p.terminate(); p.wait()
