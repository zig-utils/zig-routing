import json, random, sys, time, urllib.request
C = [(55.68,12.57),(56.16,10.20),(55.40,10.40),(57.05,9.92),(55.47,8.45),(55.49,9.47),(57.45,10.53),(54.91,9.79)]
name = sys.argv[1]; random.seed(7)
def ask(body):
    q = urllib.request.Request('http://localhost:8002/route', json.dumps(body).encode(), {'Content-Type': 'application/json'})
    t = time.time()
    try: r = json.loads(urllib.request.urlopen(q, timeout=600).read())
    except urllib.error.HTTPError as e: return None, e.read()[:100]
    return (time.time()-t)*1000, r['trip']['summary']
for _ in range(120):
    try: urllib.request.urlopen('http://localhost:8002/status', timeout=2); break
    except Exception: time.sleep(1)
else: print('| %s | did not start |' % name); sys.exit(1)
near = lambda c: {'lat': round(c[0]+random.uniform(-.15,.15), 5), 'lon': round(c[1]+random.uniform(-.15,.15), 5)}
trips = [(near(a), near(b)) for a, b in (random.sample(C, 2) for _ in range(300))]
for radius in (None, 2000):
    with_radius = [[p if radius is None else {**p, 'radius': radius} for p in t] for t in trips]
    ask({'locations': with_radius[0], 'costing': 'auto'})
    for t in with_radius: ask({'locations': t, 'costing': 'auto'})
    got = [ask({'locations': t, 'costing': 'auto', 'id': 'again'}) for t in with_radius]
    ms = sorted(g[0] for g in got if g[0] is not None); secs = sum(g[1]['time'] for g in got if g[0] is not None)
    print('| %s | radius %s | %d answered | p50 %.1f | p95 %.1f ms | %.0f s in all |' % (name, radius, len(ms), ms[len(ms)//2], ms[int(len(ms)*.95)], secs), flush=True)
