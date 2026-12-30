import collections, json, math, random, urllib.error, urllib.request
V, L, S, G = 8002, 8001, 8003, 8004
def ask(port, path, body):
    try:
        with urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{port}{path}', json.dumps(body).encode()), timeout=60) as r: return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        try: return e.code, json.load(e)
        except Exception: return e.code, {}
    except Exception as e: return 0, {'error': str(e)}
def decode(s):
    out, i, a, b = [], 0, 0, 0
    while i < len(s):
        for k in range(2):
            v = n = 0
            while True:
                c = ord(s[i]) - 63; i += 1; v |= (c & 31) << n; n += 5
                if c < 32: break
            v = ~(v >> 1) if v & 1 else v >> 1
            if k: b += v
            else: a += v
        out.append((a / 1e6, b / 1e6))
    return out
def metres(p, q): return math.hypot((p[0]-q[0])*111320, (p[1]-q[1])*111320*math.cos(math.radians(p[0])))
def trip(answer):
    t = answer['trip']; leg = t['legs'][0]; line = decode(leg['shape'])
    stops = [(m['type'], line[min(m['begin_shape_index'], len(line)-1)]) for m in leg['maneuvers'] if 'BSS' in m['instruction']]
    return {'cost': t['summary']['cost'], 'time': t['summary']['time'], 'km': t['summary']['length'], 'stops': stops, 'line': leg['shape'],
            'says': [(m['type'], m['instruction'], m.get('travel_mode')) for m in leg['maneuvers']]}
def together(a, b): return len(a['stops']) == len(b['stops']) and all(metres(p[1], q[1]) < 15 for p, q in zip(a['stops'], b['stops']))
rng = random.Random(192)
box = (48.8566, 2.3565, 48.8700, 2.3700)
def point(): return {'lat': round(rng.uniform(box[0], box[2]), 6), 'lon': round(rng.uniform(box[1], box[3]), 6)}
free = {'pedestrian': {'bss_rent_cost': 0, 'bss_rent_penalty': 0}, 'bicycle': {'bss_return_cost': 0, 'bss_return_penalty': 0}}
dear = {'pedestrian': {'bss_rent_cost': 0, 'bss_rent_penalty': 1800}, 'bicycle': {'bss_return_cost': 0, 'bss_return_penalty': 1800}}
upstream = [((48.864655,2.361374),(48.859608,2.36117),free),((48.865020,2.369113),(48.859782,2.36101),dear),((48.8601411,2.3716413),(48.8594916,2.3602581),free),((48.864218,2.362034),(48.869068,2.362151),free)]
asked = [({'lat':a[0],'lon':a[1]},{'lat':b[0],'lon':b[1]},o) for a,b,o in upstream]
for i in range(600): asked.append((point(), point(), [None, free][i % 2]))
def even(o):
    # Valhalla forgets mode_factor for the pieces of street at both ends
    o = json.loads(json.dumps(o or {})); o.setdefault('pedestrian', {})['mode_factor'] = 1; return o
def compare(name, theirs, ours, change=lambda o: o):
    n = collections.Counter(); shown = 0
    for i, (a, b, o) in enumerate(asked):
        body = {'locations': [a, b], 'costing': 'bikeshare'}
        o = change(o)
        if o: body['costing_options'] = o
        x, y = ask(theirs, '/route', body), ask(ours, '/route', body)
        if x[0] != 200 or y[0] != 200:
            n[f'status {x[0]} {y[0]}'] += 1
            if x[0] != y[0] and shown < 12: shown += 1; print('STATUS', name, i, x[0], x[1].get('error'), y[0], y[1].get('error'), json.dumps(body))
            continue
        p, q = trip(x[1]), trip(y[1]); n['asked'] += 1
        n[f"rides {len(q['stops'])//2}"] += 1
        same = together(p, q); n['same stations'] += same; n['same line'] += p['line'] == q['line']; n['same line, other cost'] += p['line'] == q['line'] and abs(q['cost'] - p['cost']) > 0.5; n['same maneuvers'] += p['says'] == q['says']
        off = q['cost'] - p['cost']; n['ours cheaper' if off < -0.5 else 'ours dearer' if off > 0.5 else 'same cost'] += 1
        if i < 4: print('UPSTREAM', name, i, p['cost'], p['time'], p['stops'], '|', q['cost'], q['time'], q['stops'])
        if (off > 0.5 or not same or (p['line'] == q['line'] and p['says'] != q['says'])) and shown < 40:
            shown += 1; print('CASE', name, i, 'cost', p['cost'], q['cost'], 'time', p['time'], q['time'], 'km', p['km'], q['km'], 'stops', p['stops'], q['stops'], json.dumps(body))
            if p['line'] == q['line']: print('  SAYS', [(s, t) for s, t in zip(p['says'], q['says']) if s != t][:3])
    print('ROUTES', name, dict(n))
def cells(name, theirs, ours):
    n = collections.Counter(); shown = 0
    for i in range(30):
        body = {'sources': [point() for _ in range(5)], 'targets': [point() for _ in range(6)], 'costing': 'bikeshare', 'verbose': True}
        if i % 2: body['costing_options'] = free
        x, y = ask(theirs, '/sources_to_targets', body), ask(ours, '/sources_to_targets', body)
        n[f'status {x[0]} {y[0]}'] += 1
        if x[0] != 200 or y[0] != 200: print('MATRIX', name, x[0], x[1].get('error'), y[0], y[1].get('error')); continue
        n['algorithm'] += x[1]['algorithm'] == y[1]['algorithm']; n['keys'] += sorted(x[1]) == sorted(y[1])
        for r, s in zip(x[1]['sources_to_targets'], y[1]['sources_to_targets']):
            for p, q in zip(r, s):
                n['cells'] += 1
                if p.get('time') is None or q.get('time') is None: n['none ' + str((p.get('time'), q.get('time')))] += 1; continue
                near = abs(p['time'] - q['time']) <= max(5, 0.01 * p['time']); n['near'] += near; n['same keys'] += sorted(p) == sorted(q)
                if 'cost' in p and 'cost' in q: n['cell ours dearer'] += q['cost'] > p['cost'] + 0.5; n['cell ours cheaper'] += q['cost'] < p['cost'] - 0.5
                if not near and shown < 12: shown += 1; print('CELL', name, i, p, q, json.dumps(body['sources'][q['from_index']]), json.dumps(body['targets'][q['to_index']]), 'free' if i % 2 else 'usual')
    print('CELLS', name, dict(n))
compare('imported graph', V, S); compare('imported graph, factor 1', V, S, even); cells('imported graph', V, S)
compare('own graph', L, G); compare('own graph, factor 1', L, G, even); cells('own graph', L, G)
