# load.py <name>: how long routes take alone and beside large matrices
import http.client, json, math, random, sys, threading, time
name = sys.argv[1]
C = [(55.68,12.57),(56.16,10.20),(55.40,10.40),(57.05,9.92),(55.47,8.45),(55.49,9.47)]
def ask(c, path, body):
    t = time.time(); c.request('POST', '/'+path, body, {'Content-Type': 'application/json'}); r = c.getresponse(); data = r.read()
    return (time.time()-t)*1000, r.status, data
def near(rng, c, r): return {'lat': round(c[0]+rng.uniform(-r, r), 5), 'lon': round(c[1]+rng.uniform(-r, r), 5)}
def conn(): return http.client.HTTPConnection('127.0.0.1', 8002, timeout=300)
rng = random.Random(7)
wanted = [json.dumps({'locations': [near(rng, rng.choice(C), .1), near(rng, rng.choice(C), .1)], 'costing': 'auto'}) for _ in range(400)]
small = [json.dumps({'sources': [near(rng, c, .05) for _ in range(5)], 'targets': [near(rng, c, .05) for _ in range(5)], 'costing': 'auto'}) for c in C*10]
def pct(v, p): v = sorted(v); return v[min(len(v)-1, int(len(v)*p))]
def routes(label, what, path):
    took, bad = [], {}
    # A new connection each time, so that the kernel picks any worker.
    for body in what:
        c = conn(); ms, status, _ = ask(c, path, body); c.close()
        if status == 200: took.append(ms)
        else: bad[status] = bad.get(status, 0)+1
    print(f'| {name} | {label} | {len(took)} answered | other {bad} | p50 {pct(took,.5):.1f} | p95 {pct(took,.95):.1f} | p99 {pct(took,.99):.1f} | most {max(took):.1f} ms |', flush=True)
routes('warm-up', wanted, 'route')
routes('routes alone', wanted, 'route'); routes('5x5 alone', small, 'sources_to_targets')
stop = False; done = []
large = [json.dumps({'sources': [near(rng, rng.choice(C), .3) for _ in range(1000)], 'targets': [near(rng, rng.choice(C), .3) for _ in range(1000)], 'costing': 'auto', 'verbose': False}) for _ in range(4)]
def press(i):
    c = conn()
    while not stop:
        ms, status, data = ask(c, 'sources_to_targets', large[i % len(large)]); done.append((ms, status))
        if status != 200: time.sleep(.05)
T = [threading.Thread(target=press, args=(i,)) for i in range(int(sys.argv[2]))]
for t in T: t.start()
time.sleep(3); routes(f'routes beside {len(T)} matrices', wanted, 'route'); routes(f'5x5 beside {len(T)} matrices', small, 'sources_to_targets')
stop = True
for t in T: t.join()
ok = [ms for ms, s in done if s == 200]
print(f'| {name} | matrices | {len(ok)} answered | other {sorted(set(s for _, s in done if s != 200))} {len(done)-len(ok)} | p50 {pct(ok,.5):.0f} ms | most {max(ok):.0f} ms |', flush=True)
