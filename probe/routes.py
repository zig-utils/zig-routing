# routes.py <dir>: where the two engines snap differently, and where their routes part
import glob, json, sys, urllib.request
def ask(port, path, body):
    q = urllib.request.Request(f'http://127.0.0.1:{port}{path}', json.dumps(body).encode(), {'Content-Type': 'application/json'})
    try: return json.loads(urllib.request.urlopen(q, timeout=60).read())
    except urllib.error.HTTPError as e: return {'error': e.code, 'text': e.read()[:200].decode()}
def edges(r):
    if not isinstance(r, list): return str(r)[:150]
    return [(e.get('edge_info', {}).get('way_id'), round(e['percent_along'], 3), round(e['distance'], 1), e['side_of_street'], e.get('outbound_reach'), e.get('inbound_reach'), e['edge']['end_node'].get('id') is not None and e['edge'].get('forward')) for e in (r[0].get('edges') or [])]
places = {}
for f in sorted(glob.glob(sys.argv[1] + '/*.tsv')):
    kind = f.split('/')[-1].split('.')[0]
    if not (kind.startswith('route') or kind in ('directions', 'upstream')): continue
    for line in open(f):
        body = json.loads(line.split('\t')[1])
        for l in body.get('locations', []): places.setdefault((kind, body.get('costing')), {})[json.dumps(l, sort_keys=True)] = l
for key, found in places.items():
    differ = 0
    for l in list(found.values())[:400]:
        a, b = (ask(p, '/locate', {'locations': [l], 'costing': key[1], 'verbose': True}) for p in (8003, 8002))
        A, B = edges(a), edges(b)
        if isinstance(A, list) and isinstance(B, list): same = sorted((x[0], x[1], x[3]) for x in A if x[0]) == sorted((x[0], x[1], x[3]) for x in B if x[0])
        else: same = type(A) == type(B)
        if not same:
            differ += 1
            if differ <= 3: print('LOCATE', key, {k: l[k] for k in ('lat', 'lon')}, '\n     ours', A, '\n     vall', B)
    print('LOCATE', key, 'differ', differ, 'of', min(400, len(found)), flush=True)
def ways(shape, costing):
    r = ask(8002, '/trace_attributes', {'encoded_polyline': shape, 'costing': costing, 'shape_match': 'edge_walk'})
    if 'edges' not in r: return [str(r)[:120]]
    out = []
    for e in r['edges']:
        k = (e.get('way_id'), e.get('use'), e.get('road_class'), e.get('surface'), e.get('begin_heading'))
        if not out or out[-1][0] != k[0]: out.append(k)
    return out
for f in sorted(glob.glob(sys.argv[1] + '/*.tsv')):
    kind = f.split('/')[-1].split('.')[0]; shown = {}
    if not (kind.startswith('route') or kind in ('directions', 'upstream')): continue
    for line in open(f):
        path, body = line.rstrip('\n').split('\t'); body = json.loads(body); z, v = ask(8003, path, body), ask(8002, path, body); mode = body.get('costing')
        if ('trip' in z) != ('trip' in v): label = 'ONLY ONE'
        elif 'trip' not in z: continue
        else:
            p, q = z['trip']['summary'], v['trip']['summary']
            if abs(p['length']-q['length']) <= max(.01, .005*q['length']) and abs(p['cost']-q['cost']) <= max(2, .002*q['cost']): continue
            label = 'DEARER' if p['cost'] > q['cost'] + 2 else 'CHEAPER' if p['cost'] < q['cost'] - 2 else 'LENGTH'
        shown[(mode, label)] = shown.get((mode, label), 0) + 1
        if shown[(mode, label)] > 2: continue
        print(label, kind, mode, json.dumps(body)[:330]); print('   ', 'ours', str(z.get('trip', {}).get('summary', z))[:300]); print('   ', 'vall', str(v.get('trip', {}).get('summary', v))[:300])
        for i in range(max(len(z.get('trip', {}).get('legs', [])), len(v.get('trip', {}).get('legs', [])))):
            W = [ways(r['trip']['legs'][i]['shape'], mode) if 'trip' in r else [] for r in (z, v)]
            if [x[0] for x in W[0]] == [x[0] for x in W[1]]: print('    leg', i, 'same ways', W[0][0], W[0][-1]); continue
            for name, x, y in (('ours only', *W), ('vall only', *W[::-1])):
                other = {w[0] for w in y}; print('    leg', i, name, [w for w in x if w[0] not in other][:14])
# The places that snap to a junction on one side only
import math
def dist(a, b): return math.hypot((a[0]-b[0])*111195, (a[1]-b[1])*111195*math.cos(math.radians(a[0])))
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
shown = 0
for l in (l for key, found in places.items() if key[0] == 'upstream' for l in found.values()):
    a, b = (ask(p, '/locate', {'locations': [l], 'costing': 'auto', 'verbose': True}) for p in (8003, 8002))
    if not all(isinstance(r, list) and r[0].get('edges') for r in (a, b)) or shown > 6: continue
    A, B = ({(e['edge_info']['way_id'], round(e['percent_along'], 2)) for e in r[0]['edges']} for r in (a, b))
    if A == B: continue
    shown += 1; print('SNAP', l)
    for port in (8003, 8002):
        for tol in (None, 0, 3, 5, 10):
            q = dict(l, **({} if tol is None else {'node_snap_tolerance': tol})); r = ask(port, '/locate', {'locations': [q], 'costing': 'auto', 'verbose': True})
            print('   ', port, tol, [(e['edge_info']['way_id'], round(e['percent_along'], 3), round(e['distance'], 2), e['edge']['geo_attributes']['length'], [round(dist((l['lat'], l['lon']), p), 2) for p in (decode(e['edge_info']['shape'])[0], decode(e['edge_info']['shape'])[-1])]) for e in r[0]['edges']][:6])
# Where our search gives up along a route that Valhalla finds
def summary(port, a, b, mode, options=None):
    body = {'locations': [dict(zip(('lat', 'lon'), p)) for p in (a, b)], 'costing': mode, 'directions_type': 'none'}
    if options: body['costing_options'] = options
    r = ask(port, '/route', body); return r['trip']['summary'] if 'trip' in r else r.get('text', '')[:70]
shown = 0
for f in sorted(glob.glob(sys.argv[1] + '/directions.*.tsv')):
    for line in open(f):
        path, body = line.rstrip('\n').split('\t'); body = json.loads(body); mode = body['costing']; z, v = ask(8003, path, body), ask(8002, path, body)
        if ('trip' in z) == ('trip' in v) or shown == 4: continue
        shown += 1; r = v if 'trip' in v else z; port = 8003 if 'trip' in v else 8002
        for leg in r['trip']['legs']:
            shape = decode(leg['shape']); start = shape[0]; t = ask(8002, '/trace_attributes', {'encoded_polyline': leg['shape'], 'costing': mode, 'shape_match': 'edge_walk'})
            if 'edges' not in t: print('BISECT', mode, str(t)[:200]); continue
            print('BISECT', mode, 'missing in', port, len(t['edges']), 'edges'); last = None
            for e in t['edges']:
                i, j = e['begin_shape_index'], e['end_shape_index']; p, q = shape[i], shape[min(i+1, len(shape)-1)]; mid = ((p[0]+q[0])/2, (p[1]+q[1])/2)
                ok = [isinstance(summary(x, a, b, mode), dict) for x in (8003, 8002) for a, b in ((start, mid), (mid, shape[-1]))]
                if ok != last: print('    from edge', e.get('way_id'), e.get('use'), e.get('road_class'), e.get('surface'), [round(x, 5) for x in mid], 'ours to/from', ok[:2], 'vall to/from', ok[2:]); last = ok
# Which edges of a bicycle route cost more with us
seen = {}
for f in sorted(glob.glob(sys.argv[1] + '/directions.*.tsv')):
    for line in open(f):
        path, body = line.rstrip('\n').split('\t'); body = json.loads(body)
        if body['costing'] not in ('bicycle', 'motor_scooter') or len(seen) > 700: continue
        v = ask(8002, path, body)
        for leg in v.get('trip', {}).get('legs', []):
            shape = decode(leg['shape']); t = ask(8002, '/trace_attributes', {'encoded_polyline': leg['shape'], 'costing': body['costing'], 'shape_match': 'edge_walk'})
            for e in t.get('edges', []):
                i, j = e['begin_shape_index'], e['end_shape_index']; key = (body['costing'], e.get('way_id'), e.get('begin_heading'))
                if key in seen or j <= i or dist(shape[i], shape[i+1]) < 20: continue
                p, q = shape[i], shape[i+1]; a, b = ((p[0]+(q[0]-p[0])*k, p[1]+(q[1]-p[1])*k) for k in (.2, .8)); A, B = (summary(x, a, b, body['costing']) for x in (8003, 8002))
                if not isinstance(A, dict) or not isinstance(B, dict) or B['time'] <= 0 or abs(A['length']-B['length']) > .003: continue
                seen[key] = (A['cost']/max(.01, B['cost']), A['time']/B['time'], B['length'], {k: e.get(k) for k in ('use', 'road_class', 'surface', 'speed', 'cycle_lane', 'bicycle_network', 'weighted_grade', 'mean_elevation', 'lane_count', 'truck_route', 'shoulder', 'density')}, e.get('way_id'), round(A['cost'], 2), round(B['cost'], 2))
groups = {}
for key, x in seen.items(): groups.setdefault((key[0], round(x[0], 2), round(x[1], 2)), []).append(x)
for g, xs in sorted(groups.items(), key=lambda t: -len(t[1])): print('EDGECOST', g, len(xs), [(x[3]['use'], x[3]['road_class'], x[3]['surface'], x[3]['speed'], x[3]['cycle_lane'], x[3]['density'], x[4], x[5], x[6]) for x in xs[:3]])
# Do the edge lengths agree?
tally = {}
for key, found in places.items():
    for l in list(found.values())[:60]:
        R = [ask(p, '/locate', {'locations': [l], 'costing': key[1], 'verbose': True}) for p in (8003, 8002)]
        if not all(isinstance(r, list) and r[0].get('edges') for r in R): continue
        A, B = ({(e['edge_info']['way_id'], e['edge'].get('forward')): (e['edge']['geo_attributes']['length'], e['edge_info']['shape']) for e in r[0]['edges']} for r in R)
        for k in A.keys() & B.keys():
            d = A[k][0]-B[k][0]; same = A[k][1] == B[k][1]; tally[(d, same)] = tally.get((d, same), 0) + 1
            if d and tally[(d, same)] <= 3:
                s = [decode(x[1]) for x in (A[k], B[k])]; print('LENGTH', k, A[k][0], B[k][0], 'shape same', same, [round(sum(dist(p, q) for p, q in zip(x, x[1:])), 2) for x in s], len(s[0]), len(s[1]))
print('LENGTHS', tally)
