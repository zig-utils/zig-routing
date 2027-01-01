"""Routes across town on a server without tables: which of them need much memory?"""
import json, random, re, sys, time, urllib.request, urllib.error
url, n = sys.argv[1], int(sys.argv[2])
centres = [(52.3702,4.8952),(51.9225,4.4792),(52.0907,5.1214),(53.2194,6.5665),(51.4416,5.4697),(52.2215,6.8937)]
rng = random.Random(7)
def rss(): return int(re.search(r'VmHWM:\s+(\d+)', open(f'/proc/{sys.argv[3]}/status').read())[1]) // 1024
def ask(body):
    t = time.time()
    try:
        with urllib.request.urlopen(url + '/route', json.dumps(body).encode(), timeout=120) as r: s, d = r.status, json.load(r)
    except urllib.error.HTTPError as e: s, d = e.code, e.read()[:200]
    return s, d, (time.time() - t) * 1000
rows, seen = [], {}
for i in range(n):
    a, o = rng.choice(centres)
    place = lambda: {'lat': round(a + (rng.random() - .5) * .06, 6), 'lon': round(o + (rng.random() - .5) * .09, 6)}
    body = {'costing': 'auto', 'locations': [place(), place()]}
    s, d, ms = ask(body); seen[s] = seen.get(s, 0) + 1
    rows.append((ms, s, body, d['trip']['summary'] if s == 200 else d))
rows.sort(key=lambda r: -r[0])
print('ASKED', seen, 'peak MB', rss(), 'p50 ms', rows[n // 2][0], 'p99', rows[n // 100][0])
for ms, s, body, d in rows[:25]:
    print('BIG', round(ms), s, [(p['lat'], p['lon']) for p in body['locations']], {k: d[k] for k in ('time', 'length', 'cost')} if s == 200 else d)
json.dump([r[2] for r in rows if r[1] == 413] + [r[2] for r in rows[:10]], open('big.json', 'w'))
