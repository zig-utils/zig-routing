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
        if 'side_of_street' in str(w['detail']) and '/locations/' in str(w['detail']):
            q = json.loads(body); at = int(str(w['detail']).split('/locations/')[1].split('/')[0]); place = q['locations'][at]
            for name, port in (('ours', ours), ('theirs', theirs)):
                r = {'locations': [place], 'verbose': True, 'costing': q['costing']}
                if 'costing_options' in q: r['costing_options'] = q['costing_options']
                d = post(port, '/locate', json.dumps(r))
                for e in (d[0].get('edges') or [] if isinstance(d, list) else []):
                    i = e.get('edge_info', {}); print('  AT', name, i.get('way_id'), e.get('edge_id', {}).get('id'), 'at', e.get('percent_along'), e.get('side_of_street'), e.get('distance'), e.get('correlated_lat'), e.get('correlated_lon'), 'reach', e.get('outbound_reach'), e.get('inbound_reach'))
            for name, d in (('ours', a), ('theirs', b)):
                for i, l in enumerate(d['trip']['legs']):
                    print('  LEG', name, i, l['summary'].get('cost'), l['summary']['length'], l['shape'][-40:], 'ends', ways(theirs, l['shape'], q)[-3:])
                print('  TOTAL', name, cost(d))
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
        if 'trip' not in a or 'trip' not in b:
            for name, d in (('ours', a), ('theirs', b)):
                if 'trip' not in d: continue
                print('  PLACES', name, json.dumps([d['trip'].get('warnings'), d['trip']['locations']])[:600])
                for leg in d['trip']['legs']:
                    print(f'  WALK {name} here', walk(ours, leg['shape'], q), 'there', walk(theirs, leg['shape'], q), 'km', leg['summary']['length'])
                    w = ways(theirs, leg['shape'], q)
                    print('  WAYS there', str(w[:6] + ['...'] + w[-6:] if isinstance(w, list) else w)[:700])
            for extra in ({'type': 'bidirectional'},):
                for keep in (True, False):
                    q2 = json.loads(body); o = q2.setdefault('costing_options', {}).setdefault(q2['costing'], {})
                    if not keep: o.pop('disable_hierarchy_pruning', None)
                    pairs = list(zip(q2['locations'], q2['locations'][1:]))
                    print('  LEGS pruned' if not keep else '  LEGS unpruned', [cost(post(theirs, '/route', json.dumps({**q2, 'locations': list(p)}))) for p in pairs])
            back = {**json.loads(body), 'locations': json.loads(body)['locations'][::-1]}
            print('  BACK theirs', cost(post(theirs, '/route', json.dumps(back))))
            print('  TIMED theirs', cost(post(theirs, '/route', json.dumps({**json.loads(body), 'date_time': {'type': 1, 'value': '2026-12-29T12:00'}}))))
            continue
        for name, d in (('ours', a), ('theirs', b)):
            for leg in d['trip']['legs']:
                print(f'  WALK {name} here', walk(ours, leg['shape'], q), 'there', walk(theirs, leg['shape'], q), 'km', leg['summary']['length'], 'cost', leg['summary'].get('time'))
        if s['name'] == 'cost-ratio':
            print('  LEGCOST ours', [(l['summary'].get('cost'), l['summary'].get('time'), l['summary']['length']) for l in a['trip']['legs']], 'theirs', [(l['summary'].get('cost'), l['summary'].get('time'), l['summary']['length']) for l in b['trip']['legs']])
            for name, port in (('ours', ours), ('theirs', theirs)):
                for l in a['trip']['legs'][:3]:
                    r = {'encoded_polyline': l['shape'], 'shape_match': 'edge_walk', 'costing': q['costing'], 'filters': {'action': 'include', 'attributes': ['edge.id', 'edge.length', 'edge.speed', 'edge.weighted_grade', 'edge.source_percent_along', 'edge.target_percent_along', 'node.elapsed_cost', 'node.elapsed_time', 'edge.sac_scale', 'edge.surface']}}
                    if 'costing_options' in q: r['costing_options'] = q['costing_options']
                    print('  EDGES', name, json.dumps(post(port, '/trace_attributes', json.dumps(r)).get('edges'))[:900])
                for pt in q['locations'][:3]:
                    r = {'locations': [pt], 'verbose': True, 'costing': q['costing']}
                    if 'costing_options' in q: r['costing_options'] = q['costing_options']
                    d = post(port, '/locate', json.dumps(r))
                    print('  LOCATE', name, [(e.get('edge_id', {}).get('value') or e.get('edge_id'), e.get('percent_along'), e.get('distance'), e.get('edge', {}).get('length'), e.get('edge', {}).get('geo_attributes'), e.get('linear_reference')) for e in (d[0].get('edges') or [] if isinstance(d, list) else [])][:6])
        same = [l['shape'] for l in a['trip']['legs']] == [l['shape'] for l in b['trip']['legs']]
        print('  SAME shape' if same else '  OTHER shape', [l['location'] if 0 else (l.get('side_of_street'), l.get('original_index')) for l in a['trip']['locations']])
        if not same or len(seen) < 4:
            for name, d in (('ours', a), ('theirs', b)): print('  WAYS', name, str([ways(ours, l['shape'], q) for l in d['trip']['legs']])[:700])
