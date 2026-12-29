import json, random
random.seed(5)
def loc(): return {'lat': round(random.uniform(52.055, 52.133), 5), 'lon': round(random.uniform(5.03, 5.15), 5)}
def write(name, path, body):
    with open(name + '.tsv', 'w') as f:
        for _ in range(200): f.write(path + '\t' + json.dumps(body(), separators=(',', ':')) + '\n')
for n in (5, 25, 50): write(f'm{n}', '/sources_to_targets', lambda: {'costing': 'auto', 'sources': [loc() for _ in range(n)], 'targets': [loc() for _ in range(n)]})
write('iso', '/isochrone', lambda: {'costing': 'auto', 'locations': [loc()], 'contours': [{'time': 10}, {'time': 20}], 'polygons': True})
