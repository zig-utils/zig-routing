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

def costs(i):
    a, b, o = asked[i]; body = {'locations': [a, b], 'costing': 'bikeshare', 'costing_options': even(o)}
    r = [ask(port, '/route', body) for port in (L, G)]
    return [z[1]['trip']['summary']['cost'] if z[0] == 200 else None for z in r]
# Ours (G) costs more than Valhalla's (L).
cases = [i for i in range(len(asked)) if (c := costs(i))[0] is not None and c[1] is not None and c[1] > c[0] + 0.5]
print('DEARER', len(cases), cases)
def plain(answer, more=()):
    leg = answer['trip']['legs'][0]
    return [(m['type'], ' '.join(m.get('street_names', [])), m['cost'], m['time'], round(m['length'] * 1000), m.get('travel_mode')) for m in leg['maneuvers']]
walk = {'pedestrian': {'mode_factor': 1, 'bss_rent_cost': 0, 'bss_rent_penalty': 0}}
for i in cases:
    a, b, o = asked[i]; o = even(o); body = {'locations': [a, b], 'costing': 'bikeshare', 'costing_options': o}
    x, y = ask(L, '/route', body), ask(G, '/route', body); p, q = trip(x[1]), trip(y[1])
    print('TRIP', i, 'theirs', p['cost'], 'ours', q['cost'], json.dumps(body))
    print('  theirs', plain(x[1])); print('  ours  ', plain(y[1]))
    foot = [ask(port, '/route', {'locations': [a, b], 'costing': 'pedestrian', 'costing_options': walk}) for port in (L, G)]
    print('  WALK', i, 'theirs', foot[0][1].get('trip', {}).get('summary', {}).get('cost'), 'ours', foot[1][1].get('trip', {}).get('summary', {}).get('cost'), 'rides', len(p['stops']) // 2, len(q['stops']) // 2)
    stops = []
    for s in p['stops'] + q['stops']:
        if not any(metres(s[1], t) < 15 for t in stops): stops.append(s[1])
    at = [{'lat': s[0], 'lon': s[1]} for s in stops]
    def leg(kind, s, t, costing, options):
        one = {'locations': [s, t], 'costing': costing, 'costing_options': options}
        r = [ask(port, '/route', one) for port in (L, G)]
        c = [(z[1]['trip']['summary']['cost'], z[1]['trip']['summary']['time'], z[1]['trip']['summary']['length']) if z[0] == 200 else (z[0], z[1].get('error')) for z in r]
        print('  LEG', kind, s['lat'], s['lon'], t['lat'], t['lon'], c[0], c[1])
        if abs(c[0][0] - c[1][0]) > 0.5 and all(z[0] == 200 for z in r): print('    theirs', plain(r[0][1])); print('    ours  ', plain(r[1][1]))
    leg('walk', a, b, 'pedestrian', walk)
    for s in at: leg('walk to', a, s, 'pedestrian', walk); leg('walk from', s, b, 'pedestrian', walk)
    for s in at:
        for t in at:
            if s is not t: leg('ride', s, t, 'bicycle', {})

def short(answer):
    return [[(e.get('way_id'), round(e.get('percent_along', -1), 4), round(e.get('distance', -1), 2), e.get('side_of_street')) for e in one.get('edges') or []] + ['nodes', [(n['lat'], n['lon']) for n in one.get('nodes') or []]] for one in answer[1]] if answer[0] == 200 else answer
for i in cases:
    a, b, o = asked[i]; o = even(o)
    x = [trip(ask(p, '/route', {'locations': [a, b], 'costing': 'bikeshare', 'costing_options': o})[1])['cost'] for p in (L, G)]
    if x[1] < x[0] + 6: continue
    for c in ('pedestrian', 'bikeshare'):
        for p, name in ((L, 'theirs'), (G, 'ours')): print('PLACE', i, c, name, short(ask(p, '/locate', {'locations': [a, b], 'costing': c, 'costing_options': o, 'verbose': False})))
    d = json.loads(json.dumps(o)); d['pedestrian']['bss_rent_penalty'] = 5000
    print('NORIDE', i, [ask(p, '/route', {'locations': [a, b], 'costing': 'bikeshare', 'costing_options': d})[1]['trip']['summary']['cost'] for p in (L, G)])
    for mode, options in (('bikeshare', o), ('pedestrian', o), ('bikeshare', d)):
        for back in ((a, b), (b, a)): print('EACH', i, mode, back == (a, b), [ask(p, '/route', {'locations': list(back), 'costing': mode, 'costing_options': options})[1]['trip']['summary']['cost'] for p in (L, G)])
