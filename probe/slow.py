# slow.py <pid> <perf>: where the time of routes and matrices goes
import json, math, random, subprocess, sys, time, urllib.request
pid, perf = sys.argv[1:3]
C = [(55.68,12.57),(56.16,10.20),(55.40,10.40),(57.05,9.92),(55.47,8.45),(55.49,9.47),(57.45,10.53),(54.91,9.79)]
random.seed(7)
def km(a, b):
    p1, p2 = math.radians(a[0]), math.radians(b[0]); d = math.radians(b[1]-a[1])
    return 6371*math.acos(min(1, math.sin(p1)*math.sin(p2)+math.cos(p1)*math.cos(p2)*math.cos(d)))
def near(c, r=0.15): return (c[0]+random.uniform(-r, r), c[1]+random.uniform(-r, r))
def loc(p, radius): return dict({'lat': round(p[0], 5), 'lon': round(p[1], 5)}, **({'radius': radius} if radius else {}))
def ask(path, body):
    q = urllib.request.Request('http://127.0.0.1:8002/'+path, json.dumps(body).encode(), {'Content-Type': 'application/json'}); t = time.time()
    try: r = json.loads(urllib.request.urlopen(q, timeout=120).read())
    except urllib.error.HTTPError as e: r = {'error': e.read()[:100].decode()}
    return (time.time()-t)*1000, r
def pct(v, p): v = sorted(v); return v[min(len(v)-1, int(len(v)*p))]
def show(name, times, bad): print(f'{name}: n {len(times)} failed {bad} p50 {pct(times,.5):.1f} p95 {pct(times,.95):.1f} max {max(times):.1f} ms', flush=True)
def profile(name, work, seconds=12):
    if not perf: return
    p = subprocess.Popen([perf, 'record', '-q', '-F', '499', '-g', '-p', pid, '-o', 'perf.data', '--', 'sleep', str(seconds)], stderr=subprocess.DEVNULL)
    end = time.time() + seconds
    while time.time() < end: work()
    p.wait(); print(f'--- profile of {name}')
    for extra in (['--no-children', '-g', 'none'], ['--children', '-g', 'none']):
        out = subprocess.run([perf, 'report', '-i', 'perf.data', '--stdio', '--percent-limit', '1.5', *extra], capture_output=True, text=True).stdout
        print('\n'.join(l[:210] for l in out.splitlines() if l.strip() and not l.startswith('#'))[:5000], flush=True)
pairs = [(a, b) for a in C for b in C if a != b]; far = sorted(pairs, key=lambda p: abs(km(*p)-430))[:14]
trips = [(near(a), near(b)) for a, b in (random.choice(far) for _ in range(150))]
for radius in (0, 200, 2000):
    for extra in ({}, {'directions_type': 'none'}):
        times, bad, worst = [], 0, []
        for a, b in trips:
            body = dict({'locations': [loc(a, radius), loc(b, radius)], 'costing': 'auto'}, **extra); ms, r = ask('route', body)
            times.append(ms); bad += 'error' in r; worst.append((ms, body, str(r)[:80]))
        show(f'route radius {radius} {extra}', times, bad)
        if not extra: print('   slowest', [(round(w[0]), w[1]['locations'], w[2][:60]) for w in sorted(worst, key=lambda w: -w[0])[:3]])
    bodies = [{'locations': [loc(a, radius), loc(b, radius)], 'costing': 'auto', 'directions_type': 'none'} for a, b in trips]
    profile(f'routes with radius {radius}', lambda: ask('route', random.choice(bodies)))
times, slow = [], []
for i in range(40):
    c = random.choice(C); s = [loc(near(c), 2000) for _ in range(25)]; t = [loc(near(c), 2000) for _ in range(25)]
    body = {'sources': s, 'targets': t, 'costing': 'auto'}; ms, r = ask('sources_to_targets', body); times.append(ms)
    missing = sum(x['time'] is None for row in r.get('sources_to_targets', []) for x in row) if 'error' not in r else -1
    slow.append((ms, missing, c, body))
show('matrix 25x25', times, 0); slow.sort(key=lambda x: -x[0])
print('   slowest', [(round(a), b, c) for a, b, c, _ in slow[:10]], 'fastest', [(round(a), b, c) for a, b, c, _ in slow[-5:]])
# the slowest pair of the slowest matrix
body = slow[0][3]; cells = []
for i, s in enumerate(body['sources'][:25]):
    ms, r = ask('sources_to_targets', {'sources': [s], 'targets': body['targets'], 'costing': 'auto'}); cells.append((round(ms), sum(x['time'] is None for x in r['sources_to_targets'][0]) if 'sources_to_targets' in r else str(r)[:80], s))
print('   by source', sorted(cells, key=lambda c: -c[0])[:6])
s = max(cells, key=lambda c: c[0])[2]; cells = []
for t in body['targets']:
    ms, r = ask('route', {'locations': [s, t], 'costing': 'auto', 'directions_type': 'none'}); cells.append((round(ms), str(r.get('trip', {}).get('summary', r))[:120], t))
print('   by target'); [print('     ', c) for c in sorted(cells, key=lambda c: -c[0])[:6]]
worst = max(cells, key=lambda c: c[0])[2]
profile('the slowest matrix pair', lambda: ask('route', {'locations': [s, worst], 'costing': 'auto', 'directions_type': 'none'}))
mid = slow[len(slow)//2][3]; profile('a median matrix', lambda: ask('sources_to_targets', mid))
one = [{'locations': [loc(near(random.choice(C)), 0)], 'costing': 'auto', 'contours': [{'time': 30}]} for _ in range(30)]
times = [ask('isochrone', b)[0] for b in one]; show('isochrone 30 min', times, 0); profile('isochrones', lambda: ask('isochrone', random.choice(one)))
