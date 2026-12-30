import json, time, urllib.parse, urllib.request, urllib.error
def get(path, **q):
    began = time.perf_counter()
    try:
        with urllib.request.urlopen('http://127.0.0.1:8002/nominatim' + path + '?' + urllib.parse.urlencode(q)) as r: body = json.load(r)
    except urllib.error.HTTPError as e: body = json.load(e)
    return body, (time.perf_counter() - began) * 1000
def show(name, path, **q):
    body = get(path, **q)[0]; rows = body if isinstance(body, list) else [body]
    print('ASK', name, '|', '; '.join(f"{r['osm_type'][0]}{r['osm_id']} {r['category']}={r['type']} {r['place_rank']} {r['importance']:.2f} {r['display_name']} {r['boundingbox']} {r.get('address')}" if 'osm_id' in r else str(r) for r in rows[:4]))
show('vaduz', '/search', q='Vaduz', addressdetails=1); show('house', '/search', q='Landstrasse 120, Vaduz', addressdetails=1); show('structured', '/search', street='120 Landstrasse', city='Vaduz')
show('town', '/search', city='Balzers'); show('settlement', '/search', q='Schaanwald', featureType='settlement'); show('museum', '/search', q='[museum]', viewbox='9.4,47.0,9.7,47.3', bounded=1)
for z in (3, 5, 8, 10, 12, 14, 15, 16, 17, 18): show(f'reverse {z}', '/reverse', lat=47.141, lon=9.5215, zoom=z)
show('country', '/lookup', osm_ids='R1155955'); body = get('/search', q='Vaduz', limit=40)[0]
ids = ','.join(r['osm_type'][0].upper() + str(r['osm_id']) for r in body); again = get('/lookup', osm_ids=ids)[0]
print('ASK same by lookup', len(body), [r['place_id'] for r in body] == [r['place_id'] for r in again])
for name, asks in (('search', [('/search', {'q': w}) for w in ('Vaduz', 'Landstrasse 120, Vaduz', 'Schaan', 'museum', 'Essanestrasse')] * 60), ('reverse', [('/reverse', {'lat': 47.05 + i / 2000, 'lon': 9.5 + i / 4000}) for i in range(300)]),
                   ('reverse, town', [('/reverse', {'lat': 47.05 + i / 2000, 'lon': 9.5 + i / 4000, 'zoom': 10}) for i in range(300)]), ('lookup of 40', [('/lookup', {'osm_ids': ids})] * 50)):
    took = sorted(get(p, **q)[1] for p, q in asks); print('TIME', 'nominatim', name, 'ms p50 %.2f p99 %.2f' % (took[len(took)//2], took[len(took)*99//100]))
