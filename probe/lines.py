"""Line locations of streets in Utrecht, written by Valhalla's encoder and by
this one, with the ways that they are on."""
import base64, collections, json, math, random, struct, subprocess, sys, urllib.error, urllib.request
def ask(path, body):
    try:
        with urllib.request.urlopen(urllib.request.Request('http://127.0.0.1:8002' + path, json.dumps(body).encode()), timeout=60) as r: return json.load(r)
    except urllib.error.HTTPError as e: return None
def decode(s):
    out, i, a, b = [], 0, 0, 0
    while i < len(s):
        for k in range(2):
            v = n = 0
            while True:
                c = ord(s[i]) - 63; i += 1; v |= (c & 31) << n; n += 5
                if c < 32: break
            v = ~(v >> 1) if v & 1 else v >> 1
            if k: b += v
            else: a += v
        out.append((a / 1e6, b / 1e6))
    return out
def metres(p, q): return math.hypot((p[0]-q[0])*111195, (p[1]-q[1])*111195*math.cos(math.radians(p[0])))
def bearing(shape):
    # To the point 20 m along.
    left, at = 20.0, shape[0]
    for q in shape[1:]:
        m = metres(at, q)
        if m >= left:
            f = left / m; at = (at[0] + f*(q[0]-at[0]), at[1] + f*(q[1]-at[1])); break
        left -= m; at = q
    p = shape[0]
    return math.degrees(math.atan2((at[1]-p[1])*math.cos(math.radians(p[0])), at[0]-p[0])) % 360
def absolute(v): return int(math.copysign(0.5, v) + v * (1 << 24) / 360)
classes = {'motorway':0,'trunk':1,'primary':2,'secondary':3,'tertiary':4,'unclassified':5,'residential':6,'service_other':7}
def form(e): return 4 if e.get('roundabout') else 6 if e.get('use') in ('ramp','turn_channel') else 1 if e['road_class'] == 'motorway' else 3
def encode(shape, edges, cuts):
    """Points at the edges `cuts`, and at the end."""
    out = bytearray([0x0b]); before = None
    for i, c in enumerate(cuts):
        last = i == len(cuts) - 1
        p = shape[edges[c]['begin_shape_index']] if c < len(edges) else shape[edges[-1]['end_shape_index']]
        if before is None:
            out += absolute(p[1]).to_bytes(3, 'big', signed=True) + absolute(p[0]).to_bytes(3, 'big', signed=True); before = p
        else:
            d = (round((p[1]-before[1])*1e5), round((p[0]-before[0])*1e5)); out += struct.pack('>hh', *d); before = (before[0]+d[1]/1e5, before[1]+d[0]/1e5)
        e = edges[min(c, len(edges)-1)]; road = classes[e['road_class']] << 3 | form(e)
        if last:
            b = bearing(shape[edges[0]['begin_shape_index']:edges[-1]['end_shape_index']+1][::-1]); out += bytes([road, int(b/11.25) & 31])
        else:
            part = edges[c:cuts[i+1]]; b = bearing(shape[edges[c]['begin_shape_index']:]); m = sum(x['length'] for x in part) * 1000
            if m > 14900: return None
            out += bytes([road, max(classes[x['road_class']] for x in part) << 5 | int(b/11.25) & 31, min(255, int(m/58.6))])
    return base64.b64encode(bytes(out)).decode()
rng = random.Random(203)
box = (51.95, 4.85, 52.25, 5.55)
def point(): return {'lat': round(rng.uniform(box[0], box[2]), 6), 'lon': round(rng.uniform(box[1], box[3]), 6)}
rows, skipped, seen = [], 0, set()
for _ in range(700):
    r = ask('/route', {'locations': [point(), point()], 'costing': 'auto', 'linear_references': True, 'directions_type': 'none'})
    if not r: skipped += 1; continue
    refs = r['trip'].get('linear_references') or r.get('linear_references'); shape = r['trip']['legs'][0]['shape']
    t = ask('/trace_attributes', {'encoded_polyline': shape, 'costing': 'auto', 'shape_match': 'edge_walk'})
    if not t or not refs or len(t['edges']) != len(refs): skipped += 1; continue
    line, edges = decode(shape), t['edges']
    # Single streets by Valhalla, but not the parts at both ends.
    for i in rng.sample(range(1, len(edges)-1), min(8, max(0, len(edges)-2))):
        if refs[i] not in seen: seen.add(refs[i]); rows.append(('street', refs[i], [(edges[i]['way_id'], round(edges[i]['length']*1000))]))
    # Stretches of several streets, on a map that is off by a few metres.
    for _ in range(4):
        n = rng.randint(4, 25)
        if len(edges) < n + 2: continue
        a = rng.randint(1, len(edges)-1-n); part = edges[a:a+n]
        off = (rng.gauss(0, 3)/111195, rng.gauss(0, 3)/68000); moved = [(p[0]+off[0], p[1]+off[1]) for p in line]
        code = encode(moved, part, sorted({*range(0, n, rng.randint(3, 6)), n}))
        if code and code not in seen: seen.add(code); rows.append(('stretch', code, [(e['way_id'], round(e['length']*1000)) for e in part]))
print('LINES', len(rows), collections.Counter(r[0] for r in rows), 'routes without', skipped)
rng.shuffle(rows)
kept = [r for r in rows if r[0] == 'street'][:2500] + [r for r in rows if r[0] == 'stretch'][:1500]
with open('openlr.utrecht.txt', 'w') as f:
    for kind, code, ways in kept:
        merged = []
        for w, m in ways:
            if merged and merged[-1][0] == w: merged[-1][1] += m
            else: merged.append([w, m])
        f.write(f"{code} {','.join(f'{w}:{m}' for w, m in merged)}\n")
