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
bodies = [{'locations': [loc(a, 200), loc(b, 200)], 'costing': 'auto', 'directions_type': 'none'} for a, b in trips]
times = [ask('route', b)[0] for b in bodies]; show('route', times, 0); profile('routes', lambda: ask('route', random.choice(bodies)))
for mode in ('auto', 'pedestrian'):
    r = 0.05 if mode == 'auto' else 0.03
    city = [{'sources': [loc(near(c, r), 200) for _ in range(50)], 'targets': [loc(near(c, r), 200) for _ in range(50)], 'costing': mode} for c in C[:4] for _ in range(3)]
    times = [ask('sources_to_targets', b)[0] for b in city]; show('urban 50x50 ' + mode, times, 0)
    rows = [{'sources': b['sources'][:1], 'targets': b['targets'], 'costing': mode} for b in city]; show('urban 1x50 ' + mode, [ask('sources_to_targets', b)[0] for b in rows], 0)
    cols = [{'sources': b['sources'], 'targets': b['targets'][:1], 'costing': mode} for b in city]; show('urban 50x1 ' + mode, [ask('sources_to_targets', b)[0] for b in cols], 0)
    one = [{'locations': [b['sources'][k], b['targets'][k]], 'costing': mode, 'directions_type': 'none'} for b in city for k in range(20)]; show('urban routes ' + mode, [ask('route', b)[0] for b in one], 0)
    profile('urban 50x50 ' + mode, lambda: ask('sources_to_targets', random.choice(city)))
