# corpus.py <dataset> <dir>: requests with maneuvers, matrices, isochrones and traces' routes
import json, random, sys
box = {'liechtenstein': (47.05, 47.26, 9.48, 9.57), 'utrecht': (52.055, 52.133, 5.03, 5.15)}[sys.argv[1]]
random.seed(11)
def loc(): return {'lat': round(random.uniform(*box[:2]), 5), 'lon': round(random.uniform(*box[2:]), 5)}
modes = ['auto', 'bicycle', 'pedestrian', 'truck', 'motor_scooter', 'taxi', 'bus', 'motorcycle']
def write(name, path, n, body):
    with open(f'{sys.argv[2]}/{name}.{sys.argv[1]}.tsv', 'w') as f:
        for i in range(n): f.write(f'{path}\t{json.dumps(body(i), separators=(",", ":"))}\n')
langs = ['en-US', 'de-DE', 'fr-FR', 'es-ES', 'nl-NL', 'pl-PL']
write('directions', '/route', 400, lambda i: {'locations': [loc() for _ in range(2 + i % 2)], 'costing': modes[i % len(modes)], 'language': langs[i % len(langs)], 'units': ['kilometers', 'miles'][i % 3 == 0]})
write('alternates', '/route', 100, lambda i: {'locations': [loc(), loc()], 'costing': modes[i % 3], 'alternates': 2, 'directions_type': 'none'})
write('matrix', '/sources_to_targets', 120, lambda i: {'sources': [loc() for _ in range(5)], 'targets': [loc() for _ in range(5)], 'costing': modes[i % len(modes)], 'verbose': i % 2 == 0})
write('isochrone', '/isochrone', 90, lambda i: {'locations': [loc()], 'costing': modes[i % 3], 'polygons': i % 2 == 0, 'contours': [{'time': 5 + i % 10}, {'distance': 2 + i % 3}]})
