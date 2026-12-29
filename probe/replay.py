import collections, glob, http.client, json, math, os, random, re, statistics, subprocess, sys, time
place = sys.argv[1]
class Server:
    def __init__(self, name, binary, port, **more):
        self.name, self.port, self.log = name, port, name + '.log'
        conf = {'httpd': {'service': {'listen': f'tcp://127.0.0.1:{port}', 'timeout_seconds': -1}}, 'zig_routing': {'bundle_path': 'graph', 'threads': 1, 'heavy_threads': 0, 'response_cache_bytes': 0, 'server_timing': True, 'log_requests': 1, 'metric_dir': name + '-metrics', **more}}
        if place == 'utrecht': conf['additional_data'] = {'elevation': 'oracle/data/utrecht/elevation'}
        os.makedirs(name + '-metrics', exist_ok=True); json.dump(conf, open(name + '.json', 'w'))
        self.out = open(self.log, 'wb'); self.proc = subprocess.Popen(['/tmp/bin/' + binary, '--config', name + '.json', 'serve'], stdout=self.out, stderr=self.out, start_new_session=True)
        for _ in range(600):
            try: self.ask('/status', '{}'); break
            except OSError: time.sleep(0.5)
        self.at = 0
    def ask(self, path, body):
        c = http.client.HTTPConnection('127.0.0.1', self.port, timeout=900); c.request('POST', path, body); r = c.getresponse(); data = r.read(); c.close()
        self.timing = dict(re.findall(r'(\w+);dur=([\d.]+)', r.getheader('Server-Timing') or '')); return r.status, data
    def settled(self):
        with open(self.log, 'rb') as f: f.seek(self.at); text = f.read()
        self.at += len(text); return sum(int(x) for x in re.findall(rb'SETTLED (\d+)', text))
    def alive(self): return self.proc.poll() is None
    def stop(self): self.proc.terminate(); self.proc.wait()
def cost(answer):
    if answer[0] != 200: return 'error', json.loads(answer[1]).get('error_code')
    return json.loads(answer[1])['trip']['summary']['cost'], round(json.loads(answer[1])['trip']['summary']['length'], 3)
requests = []
if place == 'utrecht':
    for f in sorted(glob.glob('corpora/route-*.tsv')):
        for line in open(f):
            path, body = line.rstrip('\n').split('\t'); requests.append((os.path.basename(f), json.loads(body)))
else:
    random.seed(96)
    def loc(): return {'lat': round(random.uniform(49.5, 50.1), 5), 'lon': round(random.uniform(5.95, 6.35), 5)}
    def far(a, b): return math.hypot((a['lat'] - b['lat']) * 111.2, (a['lon'] - b['lon']) * 111.2 * math.cos(math.radians(49.8)))
    for mode in ('pedestrian', 'bicycle', 'auto'):
        n = 0
        while n < 200:
            a, b = loc(), loc()
            if 10 <= far(a, b) <= 40: requests.append((mode, {'costing': mode, 'directions_type': 'none', 'locations': [a, b]})); n += 1
print('REQUESTS', dict(collections.Counter(r[0] for r in requests)))
preload = [json.dumps({'costing': m}) for m in ('auto', 'bicycle', 'pedestrian')]
flat = Server('flat', 'flat', 9001, metric_cache_bytes=0)
straight = Server('straight', 'guided', 9002, metric_cache_bytes=0)
metric = Server('metric', 'guided', 9003, metric_preload=preload)
time.sleep(40)
def unseen(body, i):
    body = json.loads(json.dumps(body)); body.setdefault('costing_options', {}).setdefault(body['costing'], {})['maneuver_penalty'] = round(3 + i * 0.01, 2); return body
everyone = [flat, straight, metric]
if place == 'utrecht':
    checked = Server('checked', 'checked', 9004, metric_preload=preload); checked_straight = Server('checked_straight', 'checked', 9005, metric_cache_bytes=0)
    time.sleep(60); everyone += [checked, checked_straight]
for kind in ('as asked', 'unseen options'):
    wrong = collections.Counter(); same = collections.Counter(); labels = collections.defaultdict(list); shown = 0
    for i, (group, body) in enumerate(requests):
        text = json.dumps(body if kind == 'as asked' else unseen(body, i)); answers = {}; counts = {}
        for s in everyone:
            if s.name.startswith('checked') and i % 3: continue
            s.settled()
            try: answers[s.name] = cost(s.ask('/route', text))
            except Exception as e: answers[s.name] = repr(e)
            counts[s.name] = s.settled()
        for name, got in answers.items():
            if name == 'flat': continue
            if got[0] == answers['flat'][0]: same[name] += 1
            else:
                wrong[name] += 1; shown += 1
                if shown < 12: print('WRONG', kind, name, got, 'flat', answers['flat'], text[:400])
        if answers['flat'][0] != 'error' and counts['metric'] and answers['flat'][1] > 10: labels[body['costing']].append((counts['flat'], counts['straight'], counts['metric']))
    print('GATEB', kind, 'same', dict(same), 'wrong', dict(wrong))
    for mode, rows in labels.items():
        if len(rows) < 5: continue
        med = [statistics.median(r[k] for r in rows) for k in range(3)]; ratio = sorted(r[1] / r[2] for r in rows)
        print('LABELS', kind, mode, 'routes', len(rows), 'median flat/straight/metric', med, 'straight over metric: median %.1f p10 %.1f total %.1f' % (statistics.median(ratio), ratio[len(ratio) // 10], sum(r[1] for r in rows) / sum(r[2] for r in rows)))
for s in everyone:
    time.sleep(1); print('ALIVE', s.name, s.alive(), dict(collections.Counter(re.findall(r'"guide":"(\w+)"', open(s.log, errors='replace').read()))))
    if not s.alive(): print(open(s.log, errors='replace').read()[-1500:])
def search(server, body, n=5):
    best = []
    for _ in range(n): a = server.ask('/route', json.dumps(body)); best.append(float(server.timing.get('search', 0)))
    return statistics.median(best), a
rows = []
for group, body in requests:
    if body['costing'] != 'auto' or len(body['locations']) != 2: continue
    base, a = search(metric, {**body, 'alternates': 0}); more, b = search(metric, {**body, 'alternates': 2})
    if a[0] != 200 or b[0] != 200: continue
    found = len(json.loads(b[1]).get('alternates') or []); rows.append((base, more, found))
for found in (0, 1, 2):
    r = [x for x in rows if x[2] == found]
    if r: print('ALTERNATES found', found, 'routes', len(r), 'median search ms base %.3f with %.3f, ratio of totals %.2f, median ratio %.2f' % (statistics.median(x[0] for x in r), statistics.median(x[1] for x in r), sum(x[1] for x in r) / sum(x[0] for x in r), statistics.median(x[1] / x[0] for x in r)))
if rows: print('ALTERNATES asked for 2: each costs %.2f times the base search in total' % ((sum(x[1] for x in rows) - sum(x[0] for x in rows)) / 2 / sum(x[0] for x in rows)))
for s in everyone: s.stop()
if place == 'utrecht':
    import urllib.request
    for i, f in enumerate(sorted(glob.glob('corpora/*.tsv')) + ['oracle/corpora/refused.txt']):
        s = Server('peak%d' % i, 'guided', 9010 + i, metric_preload=preload, admin_listen='tcp://127.0.0.1:%d' % (9040 + i)); time.sleep(12); n = 0
        for line in open(f):
            if line.startswith('#') or '\t' not in line: continue
            path, body = line.rstrip('\n').split('\t'); s.ask(path, body); n += 1
        text = urllib.request.urlopen('http://127.0.0.1:%d/metrics' % (9040 + i)).read().decode()
        print('PEAK', os.path.basename(f), n, 'requests', re.findall(r'(?m)^zr_request_memory_peak_bytes.*$', text)); s.stop()
