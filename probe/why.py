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
# 1. Which warnings does only one side give?
seen = Counter(); example = {}
for kind, path, body in lines(('route-auto-10km', 'route-foot-bike', 'directions', 'alternates')):
    for port in (8003, 8002):
        r = ask(port, path, body)
        for place, ws in (('trip', r.get('trip', {}).get('warnings', [])), ('top', r.get('warnings', []))):
            for w in ws: k = (port, kind, place, json.dumps(w)[:200]); seen[k] += 1; example.setdefault(k, json.dumps(body)[:260])
for k, n in seen.most_common(30): print('WARNING', n, k, example[k])
# 2. Where along the same road does the price part?
shown = Counter()
for kind, path, body in lines(('directions', 'route-auto-10km')):
    mode = body['costing']
    if mode in ('bicycle', 'pedestrian') or shown[mode] >= 7: continue
    z, v = ask(8003, path, body), ask(8002, path, body)
    if 'trip' not in z or 'trip' not in v: continue
    for i, (a, b) in enumerate(zip(z['trip']['legs'], v['trip']['legs'])):
        d = a['summary']['cost'] - b['summary']['cost']
        if a['shape'] != b['shape'] or abs(d) < 3: continue
        shape = decode(a['shape']); E = [edges(p, a['shape'], mode) for p in (8003, 8002)]
        if not E[0] or not E[1]: continue
        mids = []
        for e in E[1]:
            p, q = shape[e['begin_shape_index']], shape[min(e['begin_shape_index']+1, len(shape)-1)]; mids.append(((p[0]+q[0])/2, (p[1]+q[1])/2))
        print('PRICE', kind, mode, 'leg', i, 'ours minus theirs', round(d, 2), 'edges', len(E[0]), len(E[1])); shown[mode] += 1; found = False
        for j in range(1, len(mids)):
            if dist(mids[j-1], mids[j]) > 3000: continue
            s = [summary(p, mids[j-1], mids[j], mode, body.get('costing_options')) for p in (8003, 8002)]
            if None in s or abs(s[0]['length']-s[1]['length']) > .003: continue
            if abs(s[0]['cost']-s[1]['cost']) > 2:
                found = True; print('   at edge', j, 'ours', s[0]['cost'], s[0]['time'], 'theirs', s[1]['cost'], s[1]['time'])
                for k in (j-1, j):
                    for name, X in zip(('ours', 'theirs'), E):
                        if k < len(X): print('      ', name, brief(X[k]))
        if not found:
            ends = [ask(p, '/locate', {'locations': [body['locations'][i], body['locations'][i+1]], 'costing': mode, 'verbose': True}) for p in (8003, 8002)]
            for name, r in zip(('ours', 'theirs'), ends): print('   ends', name, [[(e['edge_info']['way_id'], round(e['percent_along'], 3), round(e['distance'], 1), e['outbound_reach'], e['inbound_reach'], e['side_of_street']) for e in x.get('edges', []) + x.get('filtered_edges', [])] for x in r] if isinstance(r, list) else r)
# 3. Which edges cost more on foot with the options of the corpus?
O = {'pedestrian': {'walkway_factor': .5, 'sidewalk_factor': 1, 'use_tracks': 1, 'use_living_streets': .6, 'max_hiking_difficulty': 3, 'step_penalty': 30}}
seen = {}
for kind, path, body in lines(('route-foot-bike',)):
    if body['costing'] != 'pedestrian' or len(seen) > 500: continue
    v = ask(8002, path, body)
    for leg in v.get('trip', {}).get('legs', []):
        shape = decode(leg['shape']); ours = {e.get('way_id'): e for e in edges(8003, leg['shape'], 'pedestrian')}
        for e in edges(8002, leg['shape'], 'pedestrian'):
            i, j = e['begin_shape_index'], e['end_shape_index']; key = e.get('way_id')
            if key in seen or j <= i or dist(shape[i], shape[i+1]) < 20: continue
            p, q = shape[i], shape[i+1]; a, b = ((p[0]+(q[0]-p[0])*k, p[1]+(q[1]-p[1])*k) for k in (.2, .8)); A, B = (summary(x, a, b, 'pedestrian', O) for x in (8003, 8002))
            if not A or not B or B['time'] <= 0 or abs(A['length']-B['length']) > .003: continue
            mine = ours.get(key, {}); seen[key] = (round(A['cost']/max(.01, B['cost']), 2), round(A['time']/B['time'], 2), mine.get('use'), e.get('use'), e.get('surface'), mine.get('sidewalk'), e.get('sidewalk'), mine.get('sac_scale'), e.get('sac_scale'), key)
groups = {}
for x in seen.values(): groups.setdefault(x[:4], []).append(x)
for g, xs in sorted(groups.items(), key=lambda t: -len(t[1])): print('FOOT', g, len(xs), xs[:3])
# 4. The first instruction that differs on the same road
shown = Counter()
for kind, path, body in lines(('directions', 'upstream')):
    z, v = ask(8003, path, body), ask(8002, path, body); mode = body.get('costing')
    if 'trip' not in z or 'trip' not in v: continue
    for a, b in zip(z['trip']['legs'], v['trip']['legs']):
        if a['shape'] != b['shape']: shown['shape'] += 1; continue
        A, B = a.get('maneuvers', []), b.get('maneuvers', []); d = next((i for i, (p, q) in enumerate(zip(A, B)) if (p['type'], p['instruction'], p.get('roundabout_exit_count')) != (q['type'], q['instruction'], q.get('roundabout_exit_count'))), None)
        if d is None and len(A) == len(B): shown['same'] += 1; continue
        d = d if d is not None else min(len(A), len(B)) - 1; what = (mode, A[d]['type'], B[d]['type']); shown[what] += 1
        if shown[what] > 1 or sum(1 for k in shown if isinstance(k, tuple)) > 28: continue
        print('TURN', what, len(A), len(B), 'at', d); at = min(A[d]['begin_shape_index'], B[d]['begin_shape_index'])
        for name, X in (('ours', A), ('theirs', B)): print('    ', name, [(m['type'], m['instruction'], m['begin_shape_index'], m.get('street_names'), round(m['length'], 3)) for m in X[max(0, d-1):d+2]])
        for name, p in (('ours', 8003), ('theirs', 8002)):
            for e in edges(p, a['shape'], mode):
                if at-1 <= e['end_shape_index'] <= at+3 or at <= e['begin_shape_index'] <= at+3: print('       ', name, e['begin_shape_index'], e['end_shape_index'], e.get('names'), brief(e))
print('TURNS', shown.most_common(60))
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
# 6. Snapping that is more than rounding
n = Counter()
for kind, path, body in lines(('directions', 'route-auto-10km', 'route-foot-bike')):
    for l in body['locations']:
        r = [ask(p, '/locate', {'locations': [l], 'costing': body['costing'], 'verbose': True}) for p in (8003, 8002)]
        if not all(isinstance(x, list) and x[0].get('edges') for x in r): continue
        A, B = ([(e['edge_info']['way_id'], round(e['distance']), e['outbound_reach'], e['inbound_reach'], round(e['percent_along'], 2)) for e in x[0]['edges']] for x in r)
        if [x[0] for x in sorted(A)] == [x[0] for x in sorted(B)]: n['same'] += 1; continue
        n['differs'] += 1
        if n['differs'] > 25: continue
        print('SNAP', body['costing'], l, '\n   ours  ', A, 'also', [(e['edge_info']['way_id'], round(e['distance']), e['outbound_reach'], e['inbound_reach']) for e in r[0][0].get('filtered_edges', [])], '\n   theirs', B, 'also', [(e['edge_info']['way_id'], round(e['distance']), e['outbound_reach'], e['inbound_reach']) for e in r[1][0].get('filtered_edges', [])])
print('SNAPS', dict(n))
