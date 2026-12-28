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
