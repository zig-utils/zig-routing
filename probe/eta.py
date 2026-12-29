"""Travel times of both engines for the same routes at a time of day."""
import collections, json, random, sys, time, urllib.request, urllib.error
ours, theirs, corpora = sys.argv[1], sys.argv[2], sys.argv[3:]
rnd = random.Random(200); crashes = []
def ask(server, path, body, left=8):
    try:
        with urllib.request.urlopen(urllib.request.Request(server + path, json.dumps(body).encode(), {'Content-Type': 'application/json'}), timeout=30) as r: return json.load(r)
    except urllib.error.HTTPError as e: return {'error': e.read()[:200].decode(errors='replace')}
    except Exception as e:
        if left == 0: return {'error': str(e)}
        crashes.append((path, json.dumps(body))); time.sleep(1); return ask(server, path, body, left - 1)
def total(r, key='time'): return sum(l['summary'][key] for l in r['trip']['legs'])
def shapes(r): return [l['shape'] for l in r['trip']['legs']]
rows, bad = [], collections.Counter(); worst = []; dear = []
kinds = collections.defaultdict(list)
for f in corpora:
    for line in open(f):
        path, body = line.rstrip('\n').split('\t'); body = json.loads(body)
        if path != '/route' or body['costing'] not in ('auto', 'taxi', 'bus', 'truck', 'motorcycle'): continue
        body.pop('date_time', None); body['format'] = 'json'; body.pop('shape_format', None); body.pop('alternates', None)
        body.setdefault('costing_options', {}).setdefault(body['costing'], {})['disable_hierarchy_pruning'] = True
        for kind in ('depart', 'arrive', 'none'):
            if kind != 'none': body['date_time'] = {'type': 1 if kind == 'depart' else 2, 'value': f'2027-01-{rnd.randrange(4, 25):02}T{rnd.randrange(24):02}:{rnd.randrange(60):02}'}
            else: body.pop('date_time', None)
            a, b = ask(ours, '/route', body), ask(theirs, '/route', body)
            if 'trip' not in a or 'trip' not in b:
                bad[(kind, 'both refuse' if 'trip' not in a and 'trip' not in b else 'ours only' if 'trip' not in b else 'theirs only')] += 1
                if ('trip' in a) != ('trip' in b) and bad[(kind, 'shown')] < 3: bad[(kind, 'shown')] += 1; print('ONE SIDED', kind, str(a)[:160] if 'trip' not in a else 'ok', '|', str(b)[:160] if 'trip' not in b else 'ok', json.dumps(body)[:300])
                continue
            same = shapes(a) == shapes(b); ratio = total(a) / max(total(b), 1e-9)
            kinds[kind].append((same, ratio, total(a, 'cost') / max(total(b, 'cost'), 1e-9)))
            walked = None
            if not same and len(body['locations']) == 2 and kind != 'arrive':
                walk = {'encoded_polyline': b['trip']['legs'][0]['shape'], 'shape_match': 'edge_walk', 'costing': body['costing'], 'costing_options': body['costing_options'], **({'date_time': body['date_time']} if 'date_time' in body else {})}
                w = [ask(s, '/trace_route', walk) for s in (ours, theirs)]
                if all('trip' in x for x in w): walked = total(w[0]) / max(total(w[1]), 1e-9); kinds[kind + ', their path walked'].append((True, walked, total(w[0], 'cost') / max(total(w[1], 'cost'), 1e-9)))
                else: bad[(kind, 'walk refused')] += 1
            if abs(ratio - 1) > .01: worst.append((abs(ratio - 1), kind, same, round(ratio, 4), walked and round(walked, 4), round(total(a), 1), round(total(b), 1), json.dumps(body)))
            cr = total(a, 'cost') / max(total(b, 'cost'), 1e-9)
            if same and kind != 'none': dear.append((abs(cr - 1), kind, same, round(cr, 4), None, total(a, 'cost'), total(b, 'cost'), json.dumps(body)))
for kind, rows in kinds.items():
    within = lambda i, tol, of: sum(abs(r[i] - 1) <= tol for r in of)
    same = [r for r in rows if r[0]]
    print(f'ETA | {kind} | {len(rows)} | within 1% {within(1, .01, rows)} | same path {len(same)} | of them within 1% {within(1, .01, same)}, 0.1% {within(1, .001, same)}, 0.01% {within(1, .0001, same)} | cost within 0.01% {within(2, .0001, rows)} | ours dearer by more {sum(r[2] > 1.0001 for r in rows)}, theirs {sum(r[2] < .9999 for r in rows)}')
print('REFUSED', dict((str(k), v) for k, v in bad.items() if k[1] != 'shown'))
for w in [w for w in sorted(worst, reverse=True) if w[2]][:6] + sorted(worst, reverse=True)[:8]: print('WORST', *w[1:])

def parts(r): return [(m.get('street_names') or m.get('begin_street_names') or [''], m['type'], m['length'], m['time'], m['cost']) for l in r['trip']['legs'] for m in l['maneuvers']]
for w in sorted([w for w in worst if w[2]], reverse=True)[:5] + sorted(dear, reverse=True)[:5]:
    body = json.loads(w[-1]); body['directions_type'] = 'maneuvers'
    a, b = ask(ours, '/route', body), ask(theirs, '/route', body)
    print('PARTS', w[1], w[3], body['date_time'], w[5], w[6])
    if 'trip' in a and 'trip' in b:
        for x, y in zip(parts(a), parts(b)): print('PARTS   ', '*' if abs(x[3] - y[3]) > .02 * max(1, y[3]) else ' ', x[0][0][:24], x[1], x[2], 'time', x[3], y[3], 'cost', x[4], y[4])

print('CRASHES', len(crashes)); [print('CRASHED', c, x[0], x[1][:400]) for x, c in collections.Counter(crashes).most_common(4)]

import datetime
for w in sorted([w for w in worst if w[2] and w[1] == 'arrive'], reverse=True)[:4]:
    body = json.loads(w[-1]); body['directions_type'] = 'maneuvers'; at = datetime.datetime.fromisoformat(body['date_time']['value'])
    print('STEPS', w[3], body['date_time'], json.dumps(body['locations']))
    for m in range(-12, 13):
        for kind in (2, 1):
            body['date_time'] = {'type': kind, 'value': (at + datetime.timedelta(minutes=m)).isoformat(timespec='minutes')}
            a, b = ask(ours, '/route', body), ask(theirs, '/route', body)
            if 'trip' not in a or 'trip' not in b: continue
            x, y = parts(a)[:-1], parts(b)[:-1]
            print('STEPS', kind, body['date_time']['value'], 'ours', [p[3] for p in (x[::-1] if kind == 2 else x)][:4], 'theirs', [p[3] for p in (y[::-1] if kind == 2 else y)][:4], round(total(a)), round(total(b)))
