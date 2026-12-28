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

# Where routes differ, which side is cheaper by its own price?
for f in sorted(glob.glob(sys.argv[1] + '/*.tsv')):
    kind = f.split('/')[-1].split('.')[0]
    if not (kind.startswith('route') or kind in ('directions', 'upstream')): continue
    tally = {}; shown = 0; worst = []
    for line in open(f):
        path, body = line.rstrip('\n').split('\t'); z, v = ask(8003, path, body), ask(8002, path, body); b = json.loads(body); mode = b.get('costing')
        if 'trip' not in z or 'trip' not in v:
            key = 'both refuse' if 'trip' not in z and 'trip' not in v else 'only one answers'
        else:
            p, q = z['trip']['summary'], v['trip']['summary']; d = p['cost'] - q['cost']; tol = max(1, .002*q['cost'])
            same = abs(p['length']-q['length']) <= max(.01, .005*q['length'])
            key = ('same road, ' if same else 'other road, ') + ('same cost' if abs(d) <= tol else 'ours cheaper' if d < 0 else 'ours dearer')
            if key == 'other road, ours dearer' or key.startswith('same road, ours'): worst.append((abs(d)/max(1, q['cost']), key, mode, p['cost'], q['cost'], p['length'], q['length'], p['time'], q['time'], body[:420]))
        t2 = tally.setdefault(mode, {}); t2[key] = t2.get(key, 0) + 1
    print(f'COST {kind}:'); [print('   ', m, t2) for m, t2 in tally.items()]
    for w in sorted(worst, key=lambda w: -w[0])[:8]: print('    ', w)
# The side roads along the first roundabouts whose exits are counted differently
shown = 0
for line in open(glob.glob(sys.argv[1] + '/directions.*.tsv')[0]):
    path, body = line.rstrip('\n').split('\t'); z, v = ask(8003, path, body), ask(8002, path, body)
    if 'trip' not in z or 'trip' not in v or shown == 5: continue
    for a, b in zip(z['trip']['legs'], v['trip']['legs']):
        if a['shape'] != b['shape']: continue
        ra = [(m['begin_shape_index'], m['end_shape_index'], m.get('roundabout_exit_count')) for m in a['maneuvers'] if m['type'] == 26]; rb = [(m['begin_shape_index'], m['end_shape_index'], m.get('roundabout_exit_count')) for m in b['maneuvers'] if m['type'] == 26]
        if ra == rb: continue
        shown += 1; print('ROUNDABOUT', json.loads(body)['costing'], ra, rb); at = next(p for p, q in zip(ra, rb) if p != q)
        for port in (8003, 8002):
            r = ask(port, '/trace_attributes', json.dumps({'encoded_polyline': a['shape'], 'costing': json.loads(body)['costing'], 'shape_match': 'edge_walk'}))
            for e in r.get('edges', [r]):
                if 'begin_shape_index' in e and at[0]-1 <= e['begin_shape_index'] <= at[1]+1:
                    print('   ', port, e['begin_shape_index'], e['end_shape_index'], 'roundabout', e.get('roundabout'), 'right', e.get('drive_on_right'), 'head', e.get('begin_heading'), e.get('end_heading'), e.get('way_id'), [(x.get('begin_heading'), x.get('driveability'), x.get('use')) for x in e['end_node'].get('intersecting_edges', [])])
                elif 'begin_shape_index' not in e: print('   ', port, str(e)[:200])
        break
