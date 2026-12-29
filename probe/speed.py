import http.client, json, sys, time
# Every matrix on one connection to one server after the other. The second answer counts.
lines = [l.rstrip("\n").split("\t", 1) for l in open(sys.argv[1])]
ports = [int(p) for p in sys.argv[2:]]
times = {}
for port in ports:
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=300)
    for turn in range(2):
        for path, body in lines:
            d = json.loads(body); key = (d["costing"], len(d["sources"]))
            t = time.perf_counter()
            try:
                c.request("POST", path, body); r = c.getresponse(); r.read(); ok = r.status == 200
            except Exception as e:
                print("LOST", port, e); c = http.client.HTTPConnection("127.0.0.1", port, timeout=300); time.sleep(2); continue
            if turn and ok: times.setdefault(key, {}).setdefault(port, []).append((time.perf_counter() - t) * 1000)
def at(v, q): v = sorted(v); return v[min(len(v) - 1, int(q * len(v)))]
for key in sorted(times):
    print("TIME", *key, *[f"{p}: n {len(v)} p50 {at(v, .5):.1f} p95 {at(v, .95):.1f} ms" for p, v in times[key].items()])
