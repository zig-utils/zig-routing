"""Walks across squares: how long with and without the ways across."""
import json, random, subprocess, sys, urllib.request, urllib.error
def ask(port, a, b):
    body = {'costing': 'pedestrian', 'locations': [a, b], 'directions_type': 'none'}
    try:
        with urllib.request.urlopen(f'http://127.0.0.1:{port}/route', json.dumps(body).encode(), timeout=60) as r: return json.load(r)['trip']['summary']['length']
    except urllib.error.HTTPError: return None
pts = [json.loads(l) for l in open('squares.jsonl')]
rng = random.Random(1); rng.shuffle(pts)
shorter = same = longer = new = lost = 0; gains = []
for ring in pts[:2000]:
    a, b = ring[0], ring[len(ring) // 2]
    x, y = ask(8002, a, b), ask(8003, a, b)
    if y is None: lost += x is not None; continue
    if x is None: new += 1; continue
    if y < x - 0.002: shorter += 1; gains.append(1000 * (x - y))
    elif y > x + 0.002: longer += 1; print('LONGER', a, b, x, y) if longer < 9 else None
    else: same += 1
gains.sort()
print(f'WALKS shorter={shorter} same={same} longer={longer} only_with={new} only_without={lost} median_metres_saved={gains[len(gains)//2] if gains else 0:.0f} p90={gains[len(gains)*9//10] if gains else 0:.0f}')
