"""Where a route of ours cannot be walked again."""
import json, sys, urllib.request, urllib.error
sys.path.insert(0, 'oracle')
from gps import decode
base = sys.argv[1]
def ask(action, body):
    try:
        with urllib.request.urlopen(urllib.request.Request(f'{base}/{action}', json.dumps(body).encode())) as r: return json.load(r)
    except urllib.error.HTTPError as e: return {'failed': e.read().decode()[:200]}
places = [{'lat': 52.082249, 'lon': 5.095044}, {'lat': 52.096782, 'lon': 5.086359}]
leg = ask('route', {'costing': 'auto', 'locations': places})['trip']['legs'][0]
shape = decode(leg['shape'])
print('WALK points', len(shape), json.dumps([(m['type'], m.get('street_names'), m['begin_shape_index'], m['length']) for m in leg['maneuvers']]))
def walk(points, options={}): return ask('trace_attributes', {'costing': 'auto', 'shape_match': 'edge_walk', 'shape': [{'lat': p[0], 'lon': p[1]} for p in points], **options})
print('WALK whole by points', str(walk(shape))[:200])
bad = [n for n in range(2, len(shape) + 1) if 'failed' in walk(shape[:n])]
print('WALK failing prefixes', bad)
print('WALK failing suffixes', [n for n in range(0, len(shape) - 1) if 'failed' in walk(shape[n:])])
print('WALK shape', json.dumps(shape))
for name, at in (('start', places[0]), ('end', places[1]), ('first', {'lat': shape[0][0], 'lon': shape[0][1]}), ('last', {'lat': shape[-1][0], 'lon': shape[-1][1]})):
    found = ask('locate', {'costing': 'auto', 'verbose': True, 'locations': [at]})
    for e in (found[0]['edges'] or []) if isinstance(found, list) else []:
        print('WALK', name, json.dumps({'way': e['edge_info']['way_id'], 'names': e['edge_info']['names'], 'at': e['percent_along'], 'm': e['distance'], 'lat': e['correlated_lat'], 'lon': e['correlated_lon'], 'id': e['edge_id'], 'length': e['edge']['geo_attributes']['length'], 'reach': (e.get('outbound_reach'), e.get('inbound_reach'))}))
