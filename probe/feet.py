"""Foot routes in Berlin with walkway_factor 0.6: ours unprepared, ours prepared, Valhalla."""
import http.client, json, math, random, sys, time
ours, theirs = ('127.0.0.1', 8003), ('127.0.0.1', 8002)
rnd = random.Random(101); N = 400
def ask(conn, body):
    data = json.dumps(body).encode(); t = time.perf_counter_ns()
    conn.request('POST', '/route', data, {'Content-Type': 'application/json'}); r = conn.getresponse(); text = r.read()
    return (time.perf_counter_ns() - t) / 1e6, r.status, text
def places(km):
    lat, lng = rnd.uniform(52.40, 52.60), rnd.uniform(13.20, 13.60); a = rnd.uniform(0, 2 * math.pi)
    return [{'lat': round(lat, 6), 'lon': round(lng, 6)}, {'lat': round(lat + km / 111.2 * math.sin(a), 6), 'lon': round(lng + km / 111.2 / math.cos(math.radians(lat)) * math.cos(a), 6)}]
def body(p, factor, mode='pedestrian'):
    return {'locations': p, 'costing': mode, 'costing_options': {mode: {'walkway_factor': factor}}, 'directions_type': 'none'}
c, v = http.client.HTTPConnection(*ours, timeout=60), http.client.HTTPConnection(*theirs, timeout=60)
q = lambda x, s: sorted(x)[min(len(x) - 1, int(len(x) * s))]
serial = 0
for km in (1, 5, 10):
    sets = [places(km) for _ in range(N)]; ms = {'unprepared': [], 'prepared': [], 'valhalla': []}; costs = [0, 0, 0]; bad = 0
    for round_ in range(2):
        for p in sets:
            serial += 1
            t0, s0, a0 = ask(c, body(p, round(0.6 + serial * 1e-6, 6)))
            t1, s1, a1 = ask(c, body(p, 0.6)); t2, s2, a2 = ask(v, body(p, 0.6))
            if (s0, s1, s2) != (200, 200, 200): bad += 1; continue
            if round_ == 0: continue
            for k, t in zip(ms, (t0, t1, t2)): ms[k].append(t)
            x = [json.loads(z)['trip']['summary']['cost'] for z in (a0, a1, a2)]
            costs[0] += x[1] < x[2] * (1 - 1e-4); costs[1] += abs(x[1] - x[2]) <= x[2] * 1e-4; costs[2] += x[1] > x[2] * (1 + 1e-4)
    for k in ms: print(f'FEET | {km} | {k} | {len(ms[k])} | p50 {q(ms[k], .5):.2f} | p95 {q(ms[k], .95):.2f} | p99 {q(ms[k], .99):.2f} |')
    print(f'FEET costs cheaper {costs[0]} equal {costs[1]} dearer {costs[2]}, refused {bad}')
