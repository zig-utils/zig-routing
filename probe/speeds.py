"""Weekly speeds for every edge of flat Valhalla tiles, from a fixed seed."""
import base64, math, os, random, struct, sys
tiles, out = sys.argv[1:3]
rnd = random.Random(200); N, K = 2016, 200
cos = [[math.cos(math.pi / N * (n + .5) * k) for n in range(N)] for k in range(K)]
def curve():
    """Share of the usual speed in each five minutes of a week from Sunday."""
    morning, evening, width = rnd.uniform(7, 9), rnd.uniform(16, 18.5), rnd.uniform(.7, 1.6)
    deep, deeper, night = rnd.uniform(0, .5), rnd.uniform(0, .6), rnd.uniform(0, .15)
    v = []
    for n in range(N):
        day, hour = n // 288, n % 288 / 12
        work = 1 if 1 <= day <= 5 else .3
        dip = work * (deep * math.exp(-((hour - morning) / width) ** 2) + deeper * math.exp(-((hour - evening) / width) ** 2))
        v.append(1 + (night if hour < 5 else 0) - dip)
    unit = [math.sqrt(2 / N) * sum(a * b for a, b in zip(v, row)) for row in cos]
    unit[0] /= math.sqrt(2)
    return unit
curves = [curve() for _ in range(60)]
made = {}; edges = rows = 0
for root, _, files in os.walk(tiles):
    for f in files:
        if not f.endswith('.gph'): continue
        data = open(os.path.join(root, f), 'rb').read()
        tile = struct.unpack_from('<Q', data)[0] & ((1 << 46) - 1); level, number = tile & 7, tile >> 3 & ((1 << 22) - 1)
        if level != 2: continue
        counts = struct.unpack_from('<Q', data, 40)[0]; nodes, count = counts & 0x1fffff, counts >> 21 & 0x1fffff
        at = 272 + nodes * 32 + (struct.unpack_from('<I', data, 48)[0] & 0x3fffff) * 8
        lines = []
        for i in range(count):
            edges += 1; base = data[at + i * 48 + 16]
            draw = rnd.random()
            if draw < .15 or base == 0: continue  # no traffic data
            free = min(140, max(5, round(base * rnd.uniform(.8, 1.3)))); slow = max(5, round(free * rnd.uniform(.5, .95)))
            profile = ''
            if draw > .35:
                key = (rnd.randrange(len(curves)), free)
                if key not in made: made[key] = base64.b64encode(struct.pack('>200h', *[round(c * free) for c in curves[key[0]]])).decode()
                profile = made[key]
            lines.append(f'{level}/{number}/{i},{free if draw < .9 else ""},{slow if draw < .8 else ""},{profile}'.replace(',,', ',0,').replace(',,', ',0,').rstrip(','))
        rows += len(lines)
        path = os.path.join(out, os.path.relpath(os.path.join(root, f), tiles))[:-4] + '.csv'
        os.makedirs(os.path.dirname(path), exist_ok=True); open(path, 'w').write('\n'.join(lines) + '\n')
print(f'{rows} of {edges} edges have traffic data, {len(made)} different profiles')
