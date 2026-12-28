# open.py <name>: routes at 1, 2 and 5 times what the server can answer, sent whether or not it keeps up
import asyncio, json, random, sys, time
name = sys.argv[1]
C = [(55.68,12.57),(56.16,10.20),(55.40,10.40),(57.05,9.92),(55.47,8.45),(55.49,9.47)]
rng = random.Random(7)
def near(c, r): return {'lat': round(c[0]+rng.uniform(-r, r), 5), 'lon': round(c[1]+rng.uniform(-r, r), 5)}
bodies = [json.dumps({'locations': [near(rng.choice(C), .1), near(rng.choice(C), .1)], 'costing': 'auto'}).encode() for _ in range(400)]
texts = [b'POST /route HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Length: %d\r\n\r\n' % len(b) + b for b in bodies]
async def ask(text):
    t = time.perf_counter()
    try:
        r, w = await asyncio.open_connection('127.0.0.1', 8002)
        w.write(text); data = await asyncio.wait_for(r.read(), 30); w.close()
        return (time.perf_counter()-t)*1000, int(data[9:12])
    except Exception as e: return (time.perf_counter()-t)*1000, type(e).__name__
def pct(v, p): v = sorted(v); return v[min(len(v)-1, int(len(v)*p))] if v else 0
def show(label, out, seconds):
    ok = [ms for ms, s in out if s == 200]; other = {}
    for ms, s in out:
        if s != 200: other.setdefault(s, []).append(ms)
    text = ', '.join(f'{len(v)} x {s} (p50 {pct(v,.5):.1f} ms)' for s, v in other.items()) or 'none'
    print(f'| {name} | {label} | {len(ok)/seconds:.0f} answered a second | p50 {pct(ok,.5):.1f} | p95 {pct(ok,.95):.1f} | p99 {pct(ok,.99):.1f} ms | others: {text} |', flush=True)
    return len(ok)/seconds
async def closed(clients, seconds, label):
    out = []; end = time.perf_counter()+seconds
    async def one(i):
        while time.perf_counter() < end: out.append(await ask(texts[(i*37+len(out)) % len(texts)]))
    await asyncio.gather(*[one(i) for i in range(clients)]); return show(label, out, seconds)
async def opened(rate, seconds, label):
    out = []; later = []; tasks = set(); start = time.perf_counter(); n = 0; late = 0
    async def one(k):
        sent = time.perf_counter()-start; got = await ask(texts[k % len(texts)]); out.append(got)
        if sent > 3: later.append(got)
    order = random.Random(11)
    due = start
    while due < start+seconds:
        now = time.perf_counter()
        if due > now: await asyncio.sleep(due-now)
        elif now-due > .1: late += 1
        t = asyncio.create_task(one(order.randrange(len(texts)))); tasks.add(t); t.add_done_callback(tasks.discard); n += 1
        due += order.expovariate(rate)
    await asyncio.gather(*tasks); show(label+f' ({n} sent, {late} late)', out, max(seconds, time.perf_counter()-start)); show(label+' without its first 3 seconds', later, max(seconds, time.perf_counter()-start)-3)
async def main():
    await closed(2, 6, 'warm-up'); best = await closed(8, 10, 'capacity, 8 clients that wait')
    for times in (.7, 1, 2, 5): await opened(best*times, 15, f'{times} x'); await asyncio.sleep(2)
asyncio.run(main())
