import http.server, json, os, random, subprocess, threading, time, urllib.request
ZR = os.path.abspath('out/bin/zr')
base = 'https://download.geofabrik.de/europe/luxembourg-'
os.makedirs('data', exist_ok=True)
rng = random.Random(237)
def place(): return {'lat': round(rng.uniform(49.5, 50.05), 5), 'lon': round(rng.uniform(5.95, 6.4), 5)}
with open('corpus.jsonl', 'w') as f:
    for i in range(400): f.write(json.dumps({'locations': [place(), place()], 'costing': 'auto'}) + '\n')
def config(source, name='config.json', **more):
    refresh = {'directory': 'data', 'sources': [source], 'corpus': 'corpus.jsonl', **more}
    json.dump({'httpd': {'service': {'listen': 'tcp://127.0.0.1:8002'}}, 'zig_routing': {
        'bundle_path': 'data/current', 'admin_listen': 'tcp://127.0.0.1:8003', 'metric_preload': ['{"costing":"auto"}'],
        'threads': 2, 'metric_threads': 2, 'build': {'order': 'nested_dissection', 'threads': 2}, 'refresh': refresh}}, open(name, 'w'))
    return name
def refresh(cfg, *more, cpus='2-3'):
    t = time.time()
    r = subprocess.run(['taskset', '-c', cpus, ZR, '--config', cfg, 'refresh', *more], capture_output=True, text=True)
    lines = (r.stdout + r.stderr).strip().splitlines()
    print(f'REFRESH {cfg} {more} exit {r.returncode} in {time.time()-t:.1f} s'); print('\n'.join('  | ' + l[:200] for l in lines[-7:]), flush=True)
    return r.returncode
def status(): return json.load(urllib.request.urlopen('http://127.0.0.1:8003/status')).get('dataset')
def bench(name, *more):
    subprocess.run(['taskset', '-c', '2-3', ZR, 'bench', 'http://127.0.0.1:8002', '--corpus', 'corpus.jsonl', '--connections', '2', '--warmup', '3s', '--out', name, *more], check=True, capture_output=True)
    return json.load(open(name))
old, new = base + '261201.osm.pbf', base + 'latest.osm.pbf'
assert refresh(config(old, 'old.json'), cpus='0-3') == 0
import atexit
server = subprocess.Popen(['taskset', '-c', '0-1', ZR, '--config', 'old.json', 'serve'], stdout=open('server.log', 'w'), stderr=subprocess.STDOUT)
atexit.register(server.kill)
for _ in range(100):
    try: status(); break
    except Exception: time.sleep(.3)
time.sleep(3)
first = status(); print('DATASET', first)
print('BENCH KEYS', list(bench('x.json', '--duration', '3s').keys()))
p = lambda r: f"{r['throughput_rps']:.0f}/s p50 {r['latency_us']['p50']/1000:.2f} p99 {r['latency_us']['p99']/1000:.2f} p99.9 {r['latency_us']['p999']/1000:.2f} ms, status {r['errors']['status']}, transport {r['errors']['transport']}"
for i in range(3): print('BEFORE', p(bench(f'b{i}.json', '--duration', '15s')), flush=True)
# a wrong download
class Bad(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b'0' * 32 + b'  x\n' if self.path.endswith('.md5') else b'not map data' * 1000
        self.send_response(200); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
bad = http.server.ThreadingHTTPServer(('127.0.0.1', 8010), Bad); threading.Thread(target=bad.serve_forever, daemon=True).start()
assert refresh(config('http://127.0.0.1:8010/x.osm.pbf', 'bad.json')) != 0 and status() == first
# the swap under load: every request is counted
tally = {'ok': 0, 'bad': 0}; stop = threading.Event()
def load(k):
    import http.client
    lines = open('corpus.jsonl').read().split('\n')[:-1]; c = http.client.HTTPConnection('127.0.0.1', 8002, timeout=60); i = k
    while not stop.is_set():
        try:
            c.request('POST', '/route', lines[i % len(lines)]); r = c.getresponse(); r.read(); good = r.status in (200, 400)
        except Exception as e: good = False; print('  failed', repr(e)); c.close()
        tally['ok' if good else 'bad'] += 1; i += 7
ts = [threading.Thread(target=load, args=(k,), daemon=True) for k in range(3)]; [t.start() for t in ts]
done = refresh(config(new, 'new.json'))
time.sleep(3); stop.set(); [t.join() for t in ts]; print('UNDER LOAD', tally, flush=True)
if done: server.kill(); raise SystemExit('refused')
second = status(); print('DATASET', second); assert second != first
for i in range(3): print('AFTER', p(bench(f'a{i}.json', '--duration', '15s')), flush=True)
assert refresh('new.json') == 0
assert refresh('new.json', '--rollback') == 0 and status() == first
for i in range(3): print('BACK', p(bench(f'c{i}.json', '--duration', '15s')), flush=True)
assert refresh('new.json') == 0 and status() == first
print('LINKS', {n: os.readlink('data/' + n) for n in ('current', 'previous')}, os.listdir('data'), os.listdir('data/bundles'))
server.terminate(); print('SERVER exit', server.wait()); print(open('server.log').read()[-1500:])
assert tally['bad'] == 0
