# Builds nothing: asks a running server and reports latency and memory. measure.py <region>
import json, math, random, subprocess, sys, time, urllib.request
CITIES = {
 'austria': [(48.21,16.37),(47.07,15.44),(48.31,14.29),(47.81,13.05),(47.27,11.40),(46.62,14.31),(47.41,9.74),(47.50,9.74),(48.20,15.62),(47.17,14.66)],
 'poland': [(52.23,21.01),(50.06,19.94),(51.11,17.03),(52.41,16.93),(54.35,18.65),(53.43,14.55),(51.25,22.57),(53.13,23.16),(50.26,19.02),(53.78,20.49),(50.04,22.00),(51.76,19.46)],
 'germany': [(52.52,13.40),(48.14,11.58),(53.55,9.99),(50.94,6.96),(50.11,8.68),(48.78,9.18),(51.05,13.74),(54.32,10.13),(51.34,12.37),(49.45,11.08),(53.08,8.80),(48.00,7.85),(54.09,12.10),(51.23,6.78)],
 'spain': [(40.42,-3.70),(41.39,2.17),(39.47,-0.38),(37.39,-5.98),(43.26,-2.93),(41.65,-0.89),(36.72,-4.42),(42.88,-8.54),(37.99,-1.13),(41.65,-4.72),(38.88,-6.97)],
 'texas': [(29.76,-95.37),(29.42,-98.49),(32.78,-96.80),(30.27,-97.74),(31.76,-106.49),(33.58,-101.86),(27.80,-97.40),(31.85,-102.37),(26.20,-98.23),(35.22,-101.83),(27.53,-99.49),(32.35,-95.30)],
 'california': [(34.05,-118.24),(37.77,-122.42),(32.72,-117.16),(38.58,-121.49),(36.74,-119.79),(35.37,-119.02),(40.59,-122.39),(34.42,-119.70),(40.80,-124.16),(33.83,-116.55)],
 'denmark': [(55.68,12.57),(56.16,10.20),(55.40,10.40),(57.05,9.92),(55.47,8.45),(55.49,9.47),(57.45,10.53),(54.91,9.79)],
}
region = sys.argv[1]; C = CITIES[region]; random.seed(7)
def km(a, b):
    p1, p2 = math.radians(a[0]), math.radians(b[0]); d = math.radians(b[1]-a[1])
    return 6371*math.acos(min(1, math.sin(p1)*math.sin(p2)+math.cos(p1)*math.cos(p2)*math.cos(d)))
def near(c, r=0.15): return (c[0]+random.uniform(-r, r), c[1]+random.uniform(-r, r))
RADIUS = 2000
def loc(p): return dict({'lat': round(p[0], 5), 'lon': round(p[1], 5)}, **({'radius': RADIUS} if RADIUS else {}))
def ask(path, body, timeout=120):
    q = urllib.request.Request('http://localhost:8002/'+path, json.dumps(body).encode(), {'Content-Type': 'application/json'})
    t = time.time()
    try:
        r = json.loads(urllib.request.urlopen(q, timeout=timeout).read()); return (time.time()-t)*1000, r
    except Exception as e:
        why = str(e) + ' ' + (e.read()[:120].decode() if hasattr(e, 'read') else '')
        if why not in seen: seen.add(why); print('| failed |', path, why, '|', flush=True)
        return None, why
seen = set()
def pct(v, p): v = sorted(v); return v[min(len(v)-1, int(len(v)*p))] if v else float('nan')
pairs = [(a, b) for a in C for b in C if a != b]
long = sorted(pairs, key=lambda p: abs(km(*p)-430))[:14]   # about 500 km by road
def routes(n):
    out, dist, bad = [], [], 0
    for _ in range(n):
        a, b = random.choice(long); ms, r = ask('route', {'locations': [loc(near(a)), loc(near(b))], 'costing': 'auto', 'units': 'kilometers'})
        if ms is None: bad += 1
        else: out.append(ms); dist.append(r['trip']['summary']['length'])
    return out, dist, bad
told = []
def explain(body, why):
    # which source and which pairs a refused or slow matrix owes it to
    if len(told) >= 4: return
    told.append(1); rows = []
    for s in body['sources']:
        ms, r = ask('sources_to_targets', dict(body, sources=[s])); rows.append((ms if ms is not None else 1e9, s))
    rows.sort(key=lambda x: -x[0]); print('| explain |', why, [(round(a), b['lat'], b['lon']) for a, b in rows[:3]], '|', flush=True)
    for ms, s in rows[:2]:
        cells = []
        for t in body['targets']:
            a, r = ask('route', {'locations': [s, t], 'costing': body['costing'], 'directions_type': 'none'}); cells.append((round(a) if a is not None else -1, (t['lat'], t['lon']), r['trip']['summary']['cost'] if a is not None else r[:60]))
        cells.sort(key=lambda c: -c[0] if c[0] >= 0 else -1e9); print('|   pairs |', cells[:4], '... median', cells[len(cells)//2], '|', flush=True)
def matrix(n):
    out, bad = [], 0
    for _ in range(n):
        c = random.choice(C); s = [loc(near(c)) for _ in range(25)]; t = [loc(near(c)) for _ in range(25)]
        ms, r = ask('sources_to_targets', {'sources': s, 'targets': t, 'costing': 'auto'})
        if ms is None or ms > 3000: explain({'sources': s, 'targets': t, 'costing': 'auto'}, 'refused' if ms is None else round(ms))
        if ms is None: bad += 1
        else: out.append(ms)
    return out, bad
def iso(n):
    out, bad = [], 0
    for _ in range(n):
        ms, r = ask('isochrone', {'locations': [loc(near(random.choice(C)))], 'costing': 'auto', 'contours': [{'time': 30}]})
        if ms is None: bad += 1
        else: out.append(ms)
    return out, bad
def memory():
    s = dict(l.split() for l in open('/sys/fs/cgroup/system.slice/zr.service/memory.stat'))
    return ' '.join(f'{k} {int(s[k])/1e9:.2f} GB' for k in ['anon', 'file', 'active_file'])
def line(name, v, bad, extra=''): print(f'| {region} | {name} | {len(v)} | {bad} | {pct(v,.5):.0f} | {pct(v,.95):.0f} | {extra} |', flush=True)
print('| region | what | n | failed | p50 ms | p95 ms | |', flush=True)
v, d, b = routes(40); line('route, cold', v, b, f'{pct(d,.5):.0f} km'); print('| memory after cold |', memory(), '|')
v, d, b = routes(300); line('route, warm', v, b, f'{pct(d,.5):.0f} km, {min(d):.0f} to {max(d):.0f}')
v, b = matrix(60); line('matrix 25x25', v, b)
def big(name, size, n, radius, costing):
    out, bad = [], 0
    for _ in range(n):
        c = random.choice(C[:6]); s = [loc(near(c, radius)) for _ in range(size)]; t = [loc(near(c, radius)) for _ in range(size)]
        ms, r = ask('sources_to_targets', {'sources': s, 'targets': t, 'costing': costing}, 900)
        if ms is None: bad += 1
        else: out.append(ms)
    line(name, out, bad)
big('matrix 50x50 urban, car', 50, 8, 0.05, 'auto'); big('matrix 50x50 urban, foot', 50, 4, 0.03, 'pedestrian'); big('matrix 200x200 regional, car', 200, 2, 0.6, 'auto')
v, b = iso(100); line('isochrone 30 min', v, b); print('| memory after all |', memory(), '|')
# As MapsHQ asks: no radius, so a place is matched to the street next to it.
RADIUS = 0; told = [1] * 4
v, d, b = routes(300); line('no radius: route', v, b, f'{pct(d,.5):.0f} km')
v, b = matrix(60); line('no radius: matrix 25x25', v, b)
big('no radius: matrix 50x50 urban, car', 50, 12, 0.05, 'auto'); big('no radius: matrix 50x50 urban, foot', 50, 12, 0.03, 'pedestrian'); big('no radius: matrix 200x200 regional, car', 200, 3, 0.6, 'auto')
v, b = iso(100); line('no radius: isochrone 30 min', v, b); print('| memory at the end |', memory(), '|')
