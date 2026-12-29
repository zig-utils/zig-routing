"""odd.py <corpus> <r.json> <ours> <theirs>: every odd request, with each server's cost of both routes."""
import json, sys, urllib.request
corpus, report, ours, theirs = sys.argv[1:5]
lines = open(corpus).read().split('\n')
def post(port, path, body):
    r = urllib.request.Request(f'http://127.0.0.1:{port}{path}', data=body.encode(), headers={'content-type': 'application/json'})
    try: return json.load(urllib.request.urlopen(r, timeout=60))
    except urllib.error.HTTPError as e: return json.loads(e.read() or b'{}')
    except Exception as e: return {'error_code': type(e).__name__, 'error': str(e)[:80]}
def cost(d): return d['trip']['summary']['cost'] if 'trip' in d else (d.get('error_code'), d.get('error'))
def walk(port, shape, q, how='edge_walk'):
    b = {'encoded_polyline': shape, 'shape_match': how, 'costing': q['costing']}
    if port == ours: b['directions_type'] = 'none'
    if 'costing_options' in q: b['costing_options'] = q['costing_options']
    return cost(post(port, '/trace_route', json.dumps(b)))
def ways(port, shape, q):
    b = {'encoded_polyline': shape, 'shape_match': 'edge_walk', 'costing': q['costing'], 'filters': {'action': 'include', 'attributes': ['edge.way_id', 'edge.length', 'edge.use', 'edge.surface', 'edge.sac_scale', 'node.elapsed_cost']}}
    if 'costing_options' in q: b['costing_options'] = q['costing_options']
    d = post(port, '/trace_attributes', json.dumps(b))
    return [(e.get('way_id'), e.get('use'), round(e.get('length', 0) * 1000)) for e in d.get('edges', [])] or d.get('error')
seen = set()
for s in json.load(open(report))['scorers']:
    if s['name'] != 'json-schema': continue
    for w in s['worst'][:4]:
        raw = lines[w['line'] - 1]; path, body = raw.split('\t', 1) if '\t' in raw else ('/route', raw)
        a, b = post(ours, path, body), post(theirs, path, body)
        print('ODD json-schema', w['line'], w['detail'], body[:700])
        for name, d in (('ours', a), ('theirs', b)): print('  H', name, json.dumps([d.get('trip', {}).get('warnings'), d.get('trip', {}).get('locations')])[:900])
for s in json.load(open(report))['scorers']:
    if s['gate'] not in 'BC' and s['name'] not in ('status', 'errors'): continue
    for w in s['worst'][:8]:
        n = w['line']
        if n in seen: continue
        seen.add(n)
        raw = lines[n - 1]; path, body = raw.split('\t', 1) if '\t' in raw else ('/route', raw)
        q = json.loads(body); a, b = post(ours, path, body), post(theirs, path, body)
        print('ODD', s['name'], n, body[:420])
        print('  COST ours', cost(a), 'theirs', cost(b))
        if 'trip' not in a or 'trip' not in b: continue
        for name, d in (('ours', a), ('theirs', b)):
            for leg in d['trip']['legs']:
                print(f'  WALK {name} here', walk(ours, leg['shape'], q), 'there', walk(theirs, leg['shape'], q), 'km', leg['summary']['length'], 'cost', leg['summary'].get('time'))
        same = [l['shape'] for l in a['trip']['legs']] == [l['shape'] for l in b['trip']['legs']]
        print('  SAME shape' if same else '  OTHER shape', [l['location'] if 0 else (l.get('side_of_street'), l.get('original_index')) for l in a['trip']['locations']])
        if not same or len(seen) < 4:
            for name, d in (('ours', a), ('theirs', b)): print('  WAYS', name, str([ways(ours, l['shape'], q) for l in d['trip']['legs']])[:700])
