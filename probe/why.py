# why.py <dir>: name the edge, node or turn behind each remaining difference
import glob, json, math, sys, urllib.request
from collections import Counter
def ask(port, path, body):
    q = urllib.request.Request(f'http://127.0.0.1:{port}{path}', json.dumps(body).encode(), {'Content-Type': 'application/json'})
    try: return json.loads(urllib.request.urlopen(q, timeout=60).read())
    except urllib.error.HTTPError as e: return {'error': e.code, 'text': e.read()[:200].decode()}
def decode(s, k=1e6):
    out, i, la, lo = [], 0, 0, 0
    while i < len(s):
        for which in (0, 1):
            shift = r = 0
            while True:
                b = ord(s[i]) - 63; i += 1; r |= (b & 31) << shift; shift += 5
                if b < 32: break
            d = ~(r >> 1) if r & 1 else r >> 1
            if which: lo += d
            else: la += d
        out.append((la/k, lo/k))
    return out
def dist(a, b): return math.hypot((a[0]-b[0])*111195, (a[1]-b[1])*111195*math.cos(math.radians(a[0])))
def lines(kinds):
    for f in sorted(glob.glob(sys.argv[1] + '/*.tsv')):
        kind = f.split('/')[-1].split('.')[0]
        if kind in kinds:
            for line in open(f): path, body = line.rstrip('\n').split('\t'); yield kind, path, json.loads(body)
def summary(port, a, b, mode, options=None):
    body = {'locations': [dict(zip(('lat', 'lon'), p)) for p in (a, b)], 'costing': mode, 'directions_type': 'none'}
    if options: body['costing_options'] = options
    r = ask(port, '/route', body); return r['trip']['summary'] if 'trip' in r else None
def edges(port, shape, mode): return ask(port, '/trace_attributes', {'encoded_polyline': shape, 'costing': mode, 'shape_match': 'edge_walk'}).get('edges', [])
KEYS = ('way_id', 'use', 'road_class', 'surface', 'speed', 'density', 'toll', 'roundabout', 'internal_intersection', 'destination_only', 'traffic_signal', 'begin_heading', 'end_heading', 'length', 'travel_mode', 'lane_count')
def brief(e): return {k: e.get(k) for k in KEYS if e.get(k) not in (None, False)} | {'node': {k: v for k, v in e.get('end_node', {}).items() if k not in ('elapsed_time', 'intersecting_edges', 'admin_index', 'time_zone')}, 'cross': [(x.get('begin_heading'), x.get('driveability'), x.get('use')) for x in e.get('end_node', {}).get('intersecting_edges', [])]}

def legs(port, path, body): r = ask(port, path, body); return r['trip']['legs'] if 'trip' in r else []
def along(leg, mode):
    """The edges of a leg with a point in the middle of each and the cost so far."""
    shape = decode(leg['shape']); out = []
    for e in edges(8002, leg['shape'], mode):
        i, j = e['begin_shape_index'], e['end_shape_index']; k = (i+j)//2; p, q = shape[k], shape[min(k+1, len(shape)-1)]
        out.append((e, ((p[0]+q[0])/2, (p[1]+q[1])/2)))
    return shape, out
# 1. How do the shapes of the same road differ?
how = Counter()
for kind, path, body in lines(('directions', 'route-auto-10km')):
    for a, b in zip(legs(8003, path, body), legs(8002, path, body)):
        A, B = decode(a['shape']), decode(b['shape'])
        if a['shape'] == b['shape']: how['equal'] += 1
        elif A[1:-1] == B[1:-1]:
            how['only the ends, up to %.6f' % (max(abs(x-y) for p, q in ((A[0], B[0]), (A[-1], B[-1])) for x, y in zip(p, q)))] += 1
        elif len(A) == len(B): how['same number of points'] += 1
        elif abs(a['summary']['length']-b['summary']['length']) < .003:
            how['points %+d' % (len(A)-len(B))] += 1
        else: how['other road'] += 1
print('SHAPES', how.most_common(14))
# 2. Where along the same road does the price part?
shown = Counter(); kinds = Counter()
for kind, path, body in lines(('directions', 'route-auto-10km')):
    mode = body['costing']
    if mode in ('bicycle', 'pedestrian') or shown[mode] >= 9: continue
    for i, (a, b) in enumerate(zip(legs(8003, path, body), legs(8002, path, body))):
        d = a['summary']['cost'] - b['summary']['cost']
        if abs(d) < 2 or abs(a['summary']['length']-b['summary']['length']) > .003: continue
        shape, E = along(b, mode)
        if not E: continue
        shown[mode] += 1; found = False
        print('PRICE', kind, mode, 'leg', i, 'ours minus theirs', round(d, 2), 'time', round(a['summary']['time']-b['summary']['time'], 2), 'edges', len(E), json.dumps(body['locations']))
        for j in range(1, len(E)):
            s = [summary(p, E[j-1][1], E[j][1], mode, body.get('costing_options')) for p in (8003, 8002)]
            if None in s or abs(s[0]['length']-s[1]['length']) > .003 or abs(s[0]['cost']-s[1]['cost']) < 1.5: continue
            found = True; print('   at edge', j, 'ours', s[0]['cost'], s[0]['time'], 'theirs', s[1]['cost'], s[1]['time'], 'at', shape[E[j][0]['begin_shape_index']])
            for name, port in (('ours', 8003), ('theirs', 8002)):
                X = [e for e in edges(port, b['shape'], mode) if e['begin_shape_index'] in (E[j-1][0]['begin_shape_index'], E[j][0]['begin_shape_index'])]
                for e in X: print('      ', name, brief(e))
        if not found:
            ends = [ask(p, '/locate', {'locations': [body['locations'][i], body['locations'][i+1]], 'costing': mode, 'verbose': True}) for p in (8003, 8002)]
            for name, r in zip(('ours', 'theirs'), ends): print('   ends', name, [[(e['edge_info']['way_id'], round(e['percent_along'], 3), round(e['distance'], 1), e['outbound_reach'], e['inbound_reach']) for e in x.get('edges', [])] for x in r] if isinstance(r, list) else r)
# 3. Every edge on foot and by bicycle, at the prices of the corpora
for mode in ('pedestrian', 'bicycle'):
    seen = {}
    for kind, path, body in lines(('route-foot-bike',)):
        if body['costing'] != mode or len(seen) > 600: continue
        O = body.get('costing_options')
        for leg in legs(8002, path, body):
            shape = decode(leg['shape']); ours = {e.get('way_id'): e for e in edges(8003, leg['shape'], mode)}
            for e in edges(8002, leg['shape'], mode):
                i, key = e['begin_shape_index'], e.get('way_id')
                if key in seen or dist(shape[i], shape[i+1]) < 20: continue
                p, q = shape[i], shape[i+1]; a, b = ((p[0]+(q[0]-p[0])*k, p[1]+(q[1]-p[1])*k) for k in (.2, .8)); A, B = (summary(x, a, b, mode, O) for x in (8003, 8002))
                if not A or not B or B['cost'] <= 0 or abs(A['length']-B['length']) > .003: continue
                m = ours.get(key, {}); seen[key] = (round(A['cost']/B['cost'], 2), m.get('use'), e.get('use'), m.get('bicycle_network'), e.get('bicycle_network'), m.get('surface') == e.get('surface'), m.get('density') == e.get('density'), key)
    print('EDGES', mode, len(seen), Counter(x[0] for x in seen.values()).most_common(8))
    for x in sorted((x for x in seen.values() if abs(x[0]-1) > .011), key=lambda x: -abs(x[0]-1))[:25]: print('   EDGE', mode, x)
# 5. The node where only their moped passes
for kind, path, body in lines(('directions',)):
    if body['costing'] != 'motor_scooter': continue
    z, v = ask(8003, path, body), ask(8002, path, body)
    if 'trip' in z or 'trip' not in v: continue
    for leg in v['trip']['legs']:
        shape = decode(leg['shape']); E = edges(8002, leg['shape'], 'motor_scooter'); mids = []
        for e in E:
            p, q = shape[e['begin_shape_index']], shape[min(e['begin_shape_index']+1, len(shape)-1)]; mids.append(((p[0]+q[0])/2, (p[1]+q[1])/2))
        for j in range(1, len(mids)):
            s = [summary(p, mids[j-1], mids[j], 'motor_scooter') for p in (8003, 8002)]
            if (s[0] is None) != (s[1] is None) or (s[0] and s[1] and abs(s[0]['length']-s[1]['length']) > .05):
                print('MOPED at', j, 'ours', s[0] and s[0]['length'], 'theirs', s[1] and s[1]['length'], brief(E[j-1]), brief(E[j]))
                for name, p in (('ours', 8003), ('theirs', 8002)):
                    for at in (mids[j-1], mids[j]):
                        r = ask(p, '/locate', {'locations': [dict(zip(('lat', 'lon'), at))], 'costing': 'motor_scooter', 'verbose': True})
                        if isinstance(r, list): print('     ', name, [(x['edge_info']['way_id'], round(x['percent_along'], 2), x['outbound_reach'], x['inbound_reach'], x['edge'].get('access'), x['edge'].get('restrictions'), x['edge'].get('end_restriction'), x['edge'].get('start_restriction'), x['edge'].get('access_restriction')) for x in r[0].get('edges', [])])
        break

# 4. What do the instructions of the same leg say differently?
diff = Counter(); example = {}
for kind, path, body in lines(('directions',)):
    for a, b in zip(legs(8003, path, body), legs(8002, path, body)):
        A, B = a.get('maneuvers', []), b.get('maneuvers', [])
        if abs(a['summary']['length']-b['summary']['length']) > .003: continue
        d = next((k for k, (x, y) in enumerate(zip(A, B)) if (x['type'], x['instruction']) != (y['type'], y['instruction'])), None if len(A) == len(B) else min(len(A), len(B)))
        if d is None: diff['same'] += 1; continue
        x, y = (X[d] if d < len(X) else {} for X in (A, B)); k = (body['costing'], x.get('type'), y.get('type')); diff[k] += 1
        if diff[k] > 2: continue
        print('TURN', k, len(A), len(B), body.get('language'))
        for name, X, port, leg in (('ours', A, 8003, a), ('theirs', B, 8002, b)):
            print('    ', name, [(m['type'], m['instruction'], round(m['length'], 3)) for m in X[max(0, d-1):d+2]])
            if d < len(X):
                at = X[d]['begin_shape_index']
                for e in edges(port, leg['shape'], body['costing']):
                    if e['end_shape_index'] == at or e['begin_shape_index'] == at: print('        ', name, e.get('names'), brief(e))
print('TURNS', diff.most_common(40))
