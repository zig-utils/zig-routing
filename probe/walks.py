"""Walks across squares, from the places asked for and not from the streets that they were matched to."""
import json, math, random, urllib.request, urllib.error
def decode(s):
    out, i, v = [], 0, [0, 0]
    while i < len(s):
        for k in (0, 1):
            shift = r = 0
            while True:
                b = ord(s[i]) - 63; i += 1; r |= (b & 31) << shift; shift += 5
                if b < 32: break
            v[k] += ~(r >> 1) if r & 1 else r >> 1
        out.append((v[0] / 1e6, v[1] / 1e6))
    return out
def metres(p, q):
    k = math.pi / 180 * 6371008.8
    return math.hypot((p[0] - q[0]) * k, (p[1] - q[1]) * k * math.cos(math.radians(p[0])))
def ask(port, a, b):
    body = {'costing': 'pedestrian', 'locations': [a, b], 'directions_type': 'none'}
    try:
        with urllib.request.urlopen(f'http://127.0.0.1:{port}/route', json.dumps(body).encode(), timeout=60) as r: t = json.load(r)['trip']
    except urllib.error.HTTPError: return None
    line = [p for leg in t['legs'] for p in decode(leg['shape'])]
    gaps = metres((a['lat'], a['lon']), line[0]), metres((b['lat'], b['lon']), line[-1])
    return {'way': 1000 * t['summary']['length'], 'gaps': gaps, 'all': 1000 * t['summary']['length'] + sum(gaps), 'time': t['summary']['time'], 'cost': t['summary'].get('cost'), 'line': line}
pts = [json.loads(l) for l in open('squares.jsonl')]
rng = random.Random(1); rng.shuffle(pts)
n = dict(shorter=0, same=0, longer=0, only_with=0, only_without=0); saved, more = [], []
for ring in pts[:2000]:
    a, b = ring[0], ring[len(ring) // 2]
    x, y = ask(8002, a, b), ask(8003, a, b)
    if x is None and y is None: continue
    if y is None: n['only_without'] += 1; continue
    if x is None: n['only_with'] += 1; continue
    d = y['all'] - x['all']
    if d < -2: n['shorter'] += 1; saved.append(-d)
    elif d <= 2: n['same'] += 1
    else: n['longer'] += 1; more.append((d, a, b, x, y))
saved.sort(); more.sort(key=lambda m: -m[0])
print('WALKS', n, 'metres saved: median %.0f p90 %.0f;' % (saved[len(saved) // 2], saved[len(saved) * 9 // 10]), 'metres more: median %.0f max %.0f' % ((more[len(more) // 2][0], more[0][0]) if more else (0, 0)))
for d, a, b, x, y in more[:6] + more[len(more) // 2:][:6]:
    print('LONGER %.0f m' % d, a, b)
    for name, t in ('off', x), ('on', y): print('  %s way %.0f gaps %.1f %.1f time %.0f cost %s' % (name, t['way'], *t['gaps'], t['time'], t['cost']), t['line'][:14])
