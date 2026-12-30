import json, time, urllib.parse, urllib.request
def get(path, **q):
    began = time.perf_counter()
    with urllib.request.urlopen('http://127.0.0.1:8002/photon' + path + '?' + urllib.parse.urlencode(q, doseq=True)) as r: body = json.load(r)
    return body['features'], (time.perf_counter() - began) * 1000
def show(name, found): print('ASK', name, '|', '; '.join(' '.join(str(f['properties'].get(k, '')) for k in ('type', 'osm_key', 'osm_value', 'name', 'housenumber', 'street', 'postcode', 'city')) for f in found[0][:5]))
show('vad', get('/api', q='vad')); show('landstr', get('/api', q='landstr', limit=5)); show('landstrasse vaduz', get('/api', q='landstrasse vaduz'))
show('schaan museum', get('/api', q='museum', osm_tag='tourism')); show('city', get('/api', q='schaan', layer='city'))
show('structured', get('/structured', city='Vaduz', street='Landstrasse', housenumber='120')); show('structured town', get('/structured', city='Balzers'))
show('reverse', get('/reverse', lat=47.141, lon=9.5215, limit=5)); show('peaks', get('/api', include='osm.natural.peak', limit=5))
show('far', get('/reverse', lat=47.05, lon=9.6, radius=0.01))
words = ['v', 'va', 'vad', 'vadu', 'vaduz', 'schaan', 'landstrasse', 'landstrasse 4', 'hauptstr', 'kirchstrasse balzers', 'essanestrasse 20', 'trisenberg', 'museum', 'post', 'bnk']
for name, asks in (('forward', [('/api', {'q': w}) for w in words * 20]), ('near', [('/api', {'q': w, 'lat': 47.14, 'lon': 9.52}) for w in words * 20]),
                   ('typing error', [('/api', {'q': 'landstrase vadz'})] * 50), ('filtered', [('/api', {'include': 'osm.natural.peak'})] * 50), ('reverse', [('/reverse', {'lat': 47.05 + i / 2000, 'lon': 9.5 + i / 4000}) for i in range(300)]),
                   ('reverse, all', [('/reverse', {'lat': 47.14, 'lon': 9.52, 'radius': 5000, 'osm_tag': 'no:such'})] * 50)):
    took = sorted(get(p, **q)[1] for p, q in asks); print('TIME', name, 'ms p50 %.2f p99 %.2f' % (took[len(took)//2], took[len(took)*99//100]))
