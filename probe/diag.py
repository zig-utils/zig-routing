"""What a cold server has read after some time, and what its first requests still wait for."""
import json, os, random, signal, subprocess, sys, time, urllib.request, urllib.error
costing = sys.argv[1]
centres = [(52.3702,4.8952),(51.9225,4.4792),(52.0907,5.1214),(53.2194,6.5665),(51.4416,5.4697),(52.2215,6.8937)]
rng = random.Random(104)
def body():
    a, o = rng.choice(centres)
    p = lambda: {'lat': round(a + (rng.random() - .5) * .06, 6), 'lon': round(o + (rng.random() - .5) * .09, 6)}
    return json.dumps({'costing': costing, 'locations': [p(), p()]}).encode()
def ask(b):
    t = time.perf_counter()
    try:
        with urllib.request.urlopen('http://127.0.0.1:8002/route', b, timeout=60) as r: r.read(); s = r.status
    except urllib.error.HTTPError as e: s = e.code
    return s, (time.perf_counter() - t) * 1000
def files(): return [os.path.join(d, f) for d, _, fs in os.walk('nl') for f in fs]
def evict():
    for f in files(): subprocess.run(['dd', f'if={f}', 'iflag=nocache', 'count=0', 'status=none'], check=True)
def cached():
    out = subprocess.run(['fincore', '-b', '-n', '-o', 'RES,FILE'] + files(), capture_output=True, text=True).stdout
    return {l.split(None, 1)[1]: int(l.split(None, 1)[0]) for l in out.splitlines()}
def start(places):
    json.dump({'httpd': {'service': {'listen': 'tcp://127.0.0.1:8002'}}, 'zig_routing': {'bundle_path': 'nl', 'recent_places': places, 'threads': 2, 'metric_preload': [json.dumps({'costing': costing})]}}, open('c.json', 'w'))
    p = subprocess.Popen(['zig-out/bin/zr', '--config', 'c.json', 'serve'], stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
    while True:
        try: urllib.request.urlopen('http://127.0.0.1:8002/status', timeout=5).read(); return p
        except OSError: time.sleep(.002)
def stop(p): p.send_signal(signal.SIGTERM); p.wait()
def faults(p): return int(open(f'/proc/{p.pid}/stat').read().rsplit(')', 1)[1].split()[9])
p = start(0)
while ask(body())[0] != 200: pass
time.sleep(150)
traffic = [body() for _ in range(200)]
wanted = [b for b in (body() for _ in range(700)) if ask(b)[0] == 200][:500]
stop(p)
sizes = {f: os.path.getsize(f) for f in files()}
for f, s in sorted(sizes.items(), key=lambda x: -x[1])[:16]: print('FILE', s >> 20, 'MB', f)
p = start(64); time.sleep(1)
for b in traffic: ask(b)
stop(p)
MB = lambda d: ' '.join(f'{os.path.basename(f)}={v / 2**20:.0f}' for f, v in sorted(d.items(), key=lambda x: -x[1])[:12] if v > 2**18)
evict(); p = start(64); t0 = time.time(); was = {}
for i in range(40):
    now = cached(); print(f'READ {costing} {time.time() - t0:.2f}s total {sum(now.values()) >> 20} MB, new:', MB({f: now.get(f, 0) - was.get(f, 0) for f in now})); was = now
    time.sleep(.5)
stop(p)
k = 0
for wait in (2, 5, 10, 20):
    times, falls, grew = [], [], {}
    for _ in range(25):
        evict(); p = start(64); time.sleep(wait); before = cached(); f = faults(p)
        s, ms = ask(wanted[k % len(wanted)]); k += 1
        falls.append(faults(p) - f); times.append(ms)
        for name, v in cached().items(): grew[name] = grew.get(name, 0) + max(0, v - before.get(name, 0))
        stop(p)
    times.sort(); falls.sort()
    print(f'FIRST {costing} wait {wait}s: median {times[12]:.1f} max {times[-1]:.1f} ms, major faults median {falls[12]} max {falls[-1]}; read while asked (all 25):', MB(grew))
p = start(64); time.sleep(20)
warm = sorted(ask(b)[1] for b in wanted for _ in (0, 1))
print(f'WARM {costing} p50 {warm[len(warm)//2]:.1f} p99 {warm[len(warm)*99//100]:.1f} ms'); stop(p)
