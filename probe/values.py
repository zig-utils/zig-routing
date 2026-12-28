# values.py <dir>: compare the numbers that `zr diff` does not score
import glob, json, sys, urllib.request
def ask(port, path, body):
    q = urllib.request.Request(f'http://127.0.0.1:{port}{path}', body.encode(), {'Content-Type': 'application/json'})
    try: return json.loads(urllib.request.urlopen(q, timeout=60).read())
    except urllib.error.HTTPError as e: return {'error': e.code, 'text': e.read()[:200].decode()}
def rings(g): return g['coordinates'] if g['type'] == 'Polygon' else [r for p in g['coordinates'] for r in p] if g['type'] == 'MultiPolygon' else []
def area(r): return sum(a[0]*b[1]-b[0]*a[1] for a, b in zip(r, r[1:])) / 2
for f in sorted(glob.glob(sys.argv[1] + '/*.tsv')):
    kind = f.split('/')[-1].split('.')[0]
    if kind not in ('matrix', 'isochrone', 'directions', 'alternates'): continue
    total = same = 0; shown = 0; stats = {}
    for line in open(f):
        path, body = line.rstrip('\n').split('\t'); z, v = ask(8003, path, body), ask(8002, path, body)
        mode = json.loads(body)['costing']; bad = None; n = ok = 0
        if ('error' in z) != ('error' in v): bad = f'{str(z)[:150]} | {str(v)[:150]}'; n = 1
        elif 'error' in z or 'error_code' in z: n = ok = 1
        elif kind == 'matrix':
            if json.loads(body)['verbose']: pick = lambda r: [(c['time'], c['distance']) for row in r['sources_to_targets'] for c in row]
            else: pick = lambda r: [(t, d) for a, b in zip(r['sources_to_targets']['durations'], r['sources_to_targets']['distances']) for t, d in zip(a, b)]
            for a, b in zip(pick(z), pick(v)):
                n += 1
                if (a[0] is None) == (b[0] is None) and (a[0] is None or (abs(a[0]-b[0]) <= max(2, .01*b[0]) and abs(a[1]-b[1]) <= max(.01, .005*b[1]))): ok += 1
                elif bad is None: bad = f'{a} | {b}'
        elif kind == 'isochrone':
            for a, b in zip(z['features'], v['features']):
                n += 1; A, B = (sum(area(r) for r in rings(x['geometry'])) for x in (a, b))
                if a['properties'] == b['properties'] and abs(A-B) <= .02*max(abs(A), abs(B)): ok += 1
                elif bad is None: bad = f"{a['properties']} area {A:.3e} | {b['properties']} area {B:.3e}"
        elif kind == 'directions':
            for a, b in zip(z['trip']['legs'], v['trip']['legs']):
                n += 1; A, B = ([m['instruction'] for m in x['maneuvers']] for x in (a, b))
                if A == B: ok += 1
                elif bad is None: d = next((i for i, (p, q) in enumerate(zip(A, B)) if p != q), min(len(A), len(B))); bad = f'{len(A)}/{len(B)} at {d}: {A[d:d+2]} | {B[d:d+2]}'
        else:
            n = 1; A, B = (len(x.get('alternates', [])) for x in (z, v)); ok = int(A == B); bad = None if A == B else f'{A} | {B} alternates'
        s = stats.setdefault(mode, [0, 0]); s[0] += ok; s[1] += n
        if bad and shown < 14: shown += 1; print('  ', mode, bad, body[:260])
    print(f'VALUES {kind}:', ', '.join(f'{m} {a}/{b}' for m, (a, b) in stats.items()), flush=True)
