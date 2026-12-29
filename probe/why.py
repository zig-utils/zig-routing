# 1. Every cell with and without tables, against the route of the same server.
# 2. For cells where the other engine has a cheaper route: what it costs here, and the streets both match.
import http.client, json, sys
corpus = sys.argv[1]; T, P, V = 8003, 8005, 8002
conns = {}
def ask(port, path, body):
    for _ in range(3):
        try:
            c = conns.setdefault(port, http.client.HTTPConnection("127.0.0.1", port, timeout=120))
            c.request("POST", path, body if isinstance(body, str) else json.dumps(body)); r = c.getresponse(); t = r.read()
            return r.status, json.loads(t)
        except Exception as e:
            conns.pop(port, None); import time; time.sleep(1)
    return 0, {}
def route(port, q, i, j, **more):
    s, o = ask(port, "/route", {"locations": [q["sources"][i], q["targets"][j]], "costing": q["costing"], "directions_type": "none", **more})
    return o if s == 200 else None
def tell(o):
    if not o: return "none"
    t = o["trip"]; s = t["summary"]; sh = t["legs"][0]["shape"]
    return f"time {s['time']} cost {s.get('cost')} km {s['length']} shape {len(sh)} {sh[:12]}..{sh[-10:]}"
def close(a, b): return a == b or (a is not None and b is not None and abs(a - b) <= 2)
lines = [l.rstrip("\n").split("\t", 1) for l in open(corpus)]
for path, body in lines[:3]: ask(T, path, body)
import time; time.sleep(8)
tables = plain = 0; shown = cheaper = 0
for n, (path, body) in enumerate(lines, 1):
    q = json.loads(body)
    a, b, v = (ask(p, path, body)[1]["sources_to_targets"] for p in (T, P, V))
    for i in range(len(a)):
        for j in range(len(a[i])):
            x, y, z = a[i][j]["time"], b[i][j]["time"], v[i][j]["time"]
            if not close(x, y):
                tables += 1
                if shown < 14:
                    shown += 1
                    print("TABLES", n, i, j, "tables", x, a[i][j]["distance"], "plain", y, b[i][j]["distance"], "valhalla", z, "| route", tell(route(P, q, i, j)), "| one pair", ask(T, path, {**q, "sources": [q["sources"][i]], "targets": [q["targets"][j]]})[1]["sources_to_targets"][0][0], q["sources"][i], q["targets"][j])
            elif not close(y, z) and cheaper < 14 and z is not None and y is not None and y > z + 60:
                o, t = route(P, q, i, j), route(V, q, i, j)
                if not o or not t: continue
                co, ct = o["trip"]["summary"].get("cost", 0), t["trip"]["summary"].get("cost", 0)
                if ct + 5 >= co or ct >= 43000: continue
                cheaper += 1
                print("CHEAPER", n, i, j, q["costing"], "| ours", tell(o), "| theirs", tell(t))
                w = {"encoded_polyline": t["trip"]["legs"][0]["shape"], "costing": q["costing"], "shape_match": "edge_walk", "directions_type": "none"}
                for name, port in (("ours", P), ("theirs", V)):
                    s, r = ask(port, "/trace_route", w); print("  WALK by", name, s, tell(r) if s == 200 else json.dumps(r)[:200])
                for name, port in (("ours", P), ("theirs", V)):
                    s, r = ask(port, "/locate", {"locations": [q["sources"][i], q["targets"][j]], "costing": q["costing"], "verbose": True})
                    for k, place in enumerate(r if s == 200 else []):
                        for e in (place.get("edges") or [])[:8]:
                            print("  PLACE", name, "from" if k == 0 else "to", e["edge_info"].get("way_id"), e["edge_id"].get("value"), "at", round(e["percent_along"], 4), "m", round(e.get("distance", 0), 1), "reach", e.get("outbound_reach"), e.get("inbound_reach"), "use", e["edge"].get("use"), e["edge"].get("destination_only"), e.get("side_of_street"))
print("COUNT", corpus, "tables differ", tables)
