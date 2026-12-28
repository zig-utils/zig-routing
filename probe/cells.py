import json, os, random, sys, time, urllib.error, urllib.request
log = sys.argv[1]
C = {'Copenhagen': (55.68,12.57), 'Aarhus': (56.16,10.20), 'Kolding': (55.49,9.47)}
random.seed(7)
def near(c, r): return {'lat': round(c[0]+random.uniform(-r, r), 5), 'lon': round(c[1]+random.uniform(-r, r), 5), 'radius': 2000}
def ask(path, body):
    q = urllib.request.Request('http://127.0.0.1:8002/'+path, json.dumps(body).encode(), {'Content-Type': 'application/json'}); t = time.time()
    urllib.request.urlopen(q, timeout=120).read(); return (time.time()-t)*1000
def pct(v, p): v = sorted(v); return v[min(len(v)-1, int(len(v)*p))]
for name, c in C.items():
    for r in (0.05, 0.15):
        for costing in ('auto', 'pedestrian'):
            at = os.path.getsize(log); times = []
            for _ in range(3):
                body = {'sources': [near(c, r) for _ in range(25)], 'targets': [near(c, r) for _ in range(25)], 'costing': costing}
                try: times.append(ask('sources_to_targets', body))
                except urllib.error.HTTPError as e: print('   ', e.code, e.read()[:120])
            time.sleep(0.5)
            with open(log) as f:
                f.seek(at); rows = [[float(x) for x in l.split()[1:]] for l in f if l.startswith('CELL')]
            rows = [x for x in rows if len(x) == 11]
            if not rows or not times: print(name, r, costing, 'no rows', times); continue
            n = len(rows); mean = lambda i: sum(x[i] for x in rows)/n
            print(f"{name} {r} {costing}: {pct(times,.5):.0f} ms, cells {n}, settled mean {mean(0):.0f} p50 {pct([x[0] for x in rows],.5):.0f} p95 {pct([x[0] for x in rows],.95):.0f} labels {mean(2):.0f} steps {mean(3):.0f} cost {mean(4):.0f} bound {mean(5):.0f}")
            for label, test in (('all', lambda x: True), ('private', lambda x: x[6] > 100), ('not private', lambda x: x[6] <= 100)):
                part = [x for x in rows if test(x)]
                if part: print(f"   {label}: {len(part)/n:.0%} of cells, {sum(x[0] for x in part)/sum(x[0] for x in rows):.0%} of settled, gaps private/ferry/last/turn/rest", [round(sum(x[i] for x in part)/len(part), 1) for i in range(6, 11)], flush=True)
