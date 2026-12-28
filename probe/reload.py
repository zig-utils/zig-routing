import json, os, shutil, signal, subprocess, threading, time, urllib.request, urllib.error
os.symlink('one', 'live')
def point(path):
    os.symlink(path, 'next'); os.replace('next', 'live')
json.dump({'httpd': {'service': {'listen': 'tcp://localhost:18002'}}, 'zig_routing': {'bundle_path': 'live', 'admin_listen': 'tcp://localhost:18003', 'threads': 4,
    'metric_dir': 'metrics', 'metric_preload': ['{"costing":"auto"}']}}, open('c.json', 'w'))
os.mkdir('metrics')
log = open('server.log', 'w')
p = subprocess.Popen(['zig-out/bin/zr', 'serve', '--config', 'c.json', '--log-level', 'info'], stdout=log, stderr=log, start_new_session=True)
def call(port, path, body=None, method=None):
    r = urllib.request.Request(f'http://127.0.0.1:{port}{path}', data=body, method=method)
    try:
        with urllib.request.urlopen(r, timeout=120) as f: return f.status, f.read()
    except urllib.error.HTTPError as e: return e.code, e.read()
failed = []
def check(name, ok, detail=''):
    print('ok  ' if ok else 'FAIL', name, detail, flush=True)
    if not ok: failed.append(name)
def rss(): return int([l for l in open(f'/proc/{p.pid}/status') if l.startswith('VmRSS')][0].split()[1]) // 1024
def maps(): return sum('/one/' in l or '/two/' in l for l in open(f'/proc/{p.pid}/maps')), {n for l in open(f'/proc/{p.pid}/maps') for n in ('one', 'two') if f'/{n}/' in l}
try:
    for _ in range(100):
        try: call(18003, '/status'); break
        except OSError: time.sleep(.2)
    body = json.dumps({'costing': 'auto', 'locations': [{'lat': 47.141, 'lon': 9.521}, {'lat': 47.2215, 'lon': 9.5245}]}).encode()
    first = call(18002, '/route', body); check('a route is answered', first[0] == 200, len(first[1]))
    stop = False; seen = {}; lock = threading.Lock()
    def client():
        while not stop:
            try: s = call(18002, '/route', body)[0]
            except Exception as e: s = type(e).__name__
            with lock: seen[s] = seen.get(s, 0) + 1
    ts = [threading.Thread(target=client) for _ in range(6)]
    for t in ts: t.start()
    print('start', call(18003, '/status'), 'MB', rss())
    times = []
    for i in range(20):
        point('two' if i % 2 == 0 else 'one'); t = time.time(); s, b = call(18003, '/reload', b'', 'POST'); times.append(time.time() - t)
        if s != 200: check(f'reload {i}', False, (s, b)); break
    print('reload seconds', [round(t, 2) for t in times]); print('after 20', call(18003, '/status'), 'MB', rss())
    check('only one bundle stays mapped', maps()[1] == {'one'}, maps())
    point('two'); n = json.loads(call(18003, '/status')[1])['reloads']; os.kill(p.pid, signal.SIGHUP); time.sleep(5)
    check('SIGHUP reloads', json.loads(call(18003, '/status')[1])['reloads'] == n + 1 and maps()[1] == {'two'}, maps())
    shutil.copytree('one', 'bad'); f = 'bad/' + max(os.listdir('bad'), key=lambda x: os.path.getsize('bad/' + x)); os.truncate(f, os.path.getsize(f) // 2)
    point('bad'); r = call(18003, '/reload', b'', 'POST'); check('a cut bundle is refused', r[0] == 500 and b'section' in r[1], r)
    os.kill(p.pid, signal.SIGHUP); time.sleep(3)
    check('the old one still serves', call(18002, '/route', body)[0] == 200 and maps()[1] == {'two'})
    check('the public listener has no reload', call(18002, '/reload', b'', 'POST')[0] in (400, 404, 405), call(18002, '/reload', b'', 'POST'))
    stop = True
    for t in ts: t.join()
    check('no request failed', set(seen) == {200}, seen)
    point('one'); threading.Thread(target=lambda: call(18003, '/reload', b'', 'POST'), daemon=True).start(); os.kill(p.pid, signal.SIGTERM)
    try: check('it stops during a reload', p.wait(20) == 0, p.returncode)
    except subprocess.TimeoutExpired: check('it stops during a reload', False)
finally:
    try: os.killpg(p.pid, signal.SIGKILL)
    except ProcessLookupError: pass
    print(open('server.log').read()[-3000:])
raise SystemExit(1 if failed else 0)
