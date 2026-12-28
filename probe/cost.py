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
# Follow the elapsed cost of both along the same edges and name the steps where it parts
def walk(port, shape, mode):
    r = ask(port, '/trace_attributes', {'encoded_polyline': shape, 'costing': mode, 'shape_match': 'edge_walk'}); return r.get('edges', [])
def say(e): return {k: e.get(k) for k in KEYS if e.get(k) not in (None, False)} | {'names': e.get('names'), 'node': {k: v for k, v in e.get('end_node', {}).items() if k not in ('intersecting_edges', 'admin_index', 'time_zone')}, 'cross': [{k: v for k, v in x.items() if 'consist' not in k} for x in e.get('end_node', {}).get('intersecting_edges', [])]}
steps = Counter(); total = Counter(); shown = set()
for kind, path, body in lines(('directions', 'route-auto-10km')):
    mode = body['costing']; r = ask(8002, path, body)
    for leg in r.get('trip', {}).get('legs', []):
        A, B = walk(8003, leg['shape'], mode), walk(8002, leg['shape'], mode)
        if len(A) != len(B) or not A: total[(mode, 'other edges')] += 1; continue
        total[(mode, 'legs')] += 1; before = 0
        for i, (a, b) in enumerate(zip(A[:-1], B[:-1])):
            x, y = (e.get('end_node', {}).get('elapsed_cost') for e in (a, b))
            if x is None or y is None: continue
            gap = x - y; step = gap - before; before = gap
            if abs(step) < .3: continue
            key = (mode, A[i-1].get('way_id') if i else None, a.get('way_id'), b.get('begin_heading')); steps[key] += 1
            if key in shown or sum(k[0] == mode for k in shown) >= 8: continue
            shown.add(key); print('STEP', mode, 'at edge', i, 'of', len(A), 'ours minus theirs', round(step, 3), json.dumps(body['locations'])[:160])
            for j in (i-2, i-1, i, i+1):
                if 0 <= j < len(A): print('     ', j-i, 'ours  ', say(A[j])); print('     ', j-i, 'theirs', say(B[j]))
print('STEPS', len(steps), steps.most_common(20)); print('LEGS', sorted(total.items(), key=str))
