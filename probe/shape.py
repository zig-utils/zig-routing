# shape.py <dir>: how the points of the same road differ, in units of the sixth decimal
import glob, json, struct, sys, urllib.request, zlib
from collections import Counter
def varint(b, i):
    r = s = 0
    while True:
        x = b[i]; i += 1; r |= (x & 127) << s; s += 7
        if x < 128: return r, i
def fields(b):
    i = 0
    while i < len(b):
        k, i = varint(b, i)
        if k & 7 == 0: v, i = varint(b, i)
        elif k & 7 == 2: n, i = varint(b, i); v = b[i:i+n]; i += n
        elif k & 7 == 5: v = b[i:i+4]; i += 4
        else: v = b[i:i+8]; i += 8
        yield k >> 3, v
def packed(b):
    i = 0; t = 0
    while i < len(b): v, i = varint(b, i); t += (v >> 1) ^ -(v & 1); yield t
raw = {}
f = open(glob.glob('oracle/data/*/extract.osm.pbf')[0], 'rb')
while h := f.read(4):
    head = dict(fields(f.read(struct.unpack('>I', h)[0]))); blob = dict(fields(f.read(head[3])))
    data = zlib.decompress(blob[3]) if 3 in blob else blob.get(1, b'')
    if head[1] != b'OSMData': continue
    block = list(fields(data)); gran = dict((k, v) for k, v in block if k in (17, 19, 20)); assert gran.get(17, 100) == 100 and not gran.get(19) and not gran.get(20)
    for k, g in block:
        if k != 2: continue
        for k2, d in fields(g):
            if k2 != 2: continue
            d = dict(fields(d))
            for la, lo in zip(packed(d[8]), packed(d[9])): raw.setdefault(((la+5)//10, (lo+5)//10), []).append((la, lo))
print('nodes', sum(map(len, raw.values())))
def ask(port, path, body):
    q = urllib.request.Request(f'http://127.0.0.1:{port}{path}', json.dumps(body).encode(), {'Content-Type': 'application/json'})
    try: return json.loads(urllib.request.urlopen(q, timeout=60).read())
    except urllib.error.HTTPError as e: return {}
def decode(s):
    out, i, v = [], 0, [0, 0]
    while i < len(s):
        for w in (0, 1):
            shift = r = 0
            while True:
                b = ord(s[i]) - 63; i += 1; r |= (b & 31) << shift; shift += 5
                if b < 32: break
            v[w] += ~(r >> 1) if r & 1 else r >> 1
        out.append(tuple(v))
    return out
near = Counter(); digit = {'ours': Counter(), 'theirs': Counter()}; pts = 0; shown = 0; done = set()
for name in sorted(glob.glob(sys.argv[1] + '/*.tsv')):
    if name.split('/')[-1].split('.')[0] not in ('directions', 'route-auto-10km'): continue
    for line in open(name):
        path, body = line.rstrip('\n').split('\t'); body = json.loads(body); r = [ask(p, path, body).get('trip', {}).get('legs', []) for p in (8003, 8002)]
        for a, b in zip(*r):
            A, B = decode(a['shape']), decode(b['shape'])
            if len(A) != len(B): continue
            for k, (p, q) in enumerate(zip(A[1:-1], B[1:-1])):
                if (p, q) in done: continue
                done.add((p, q)); pts += 1; near[(p[0]-q[0], p[1]-q[1])] += 1
                c = raw.get(p, [])
                if len(c) == 1:
                    for w in (0, 1):
                        digit['ours'][(c[0][w] % 10, p[w] - c[0][w]//10)] += 1; digit['theirs'][(c[0][w] % 10, q[w] - c[0][w]//10)] += 1
                if p != q and shown < 12: shown += 1; print('  point', k + 1, 'of', len(A), 'ours', p, 'theirs', q, 'node', c[:2])
print('points', pts, 'ours minus theirs (lat, lon)', near.most_common(12))
for who, c in digit.items():
    print(who, 'seventh digit -> units above the cut value')
    for d in range(10): print('   ', d, {k[1]: v for k, v in sorted(c.items()) if k[0] == d})
