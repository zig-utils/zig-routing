# The worst cells of a report: both routes, their walks on A, and the streets that both match.
import http.client, json, re, sys, time
report, corpus, A, B = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
def ask(port, path, body):
    for _ in range(3):
        try:
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=120)
            c.request("POST", path, json.dumps(body)); r = c.getresponse(); t = r.read(); c.close()
            return r.status, json.loads(t)
        except Exception: time.sleep(1)
    return 0, {}
def points(s):
    out, i, p = [], 0, [0, 0]
    while i < len(s):
        for k in (0, 1):
            shift = value = 0
            while True:
                b = ord(s[i]) - 63; i += 1; value |= (b & 31) << shift; shift += 5
                if b < 32: break
            p[k] += ~(value >> 1) if value & 1 else value >> 1
        out.append((p[0] / 1e6, p[1] / 1e6))
    return out
lines = [l.rstrip("\n").split("\t", 1) for l in open(corpus)]
for s in json.load(open(report))["scorers"]:
    if s["name"] != "matrix-times": continue
    for w in s["worst"][:10]:
        m = re.match(r"from (\d+) to (\d+)", w["detail"])
        if not m: continue
        q = json.loads(lines[w["line"] - 1][1]); src, dst = q["sources"][int(m[1])], q["targets"][int(m[2])]
        print("FAIL", w["line"], w["detail"]); print("  PAIR", json.dumps([src, dst]))
        for name, port in (("A", A), ("B", B)):
            st, r = ask(port, "/route", {"locations": [src, dst], "costing": q["costing"], "directions_type": "none"})
            if st != 200: print("  ROUTE", name, st, json.dumps(r)[:200]); continue
            t = r["trip"]; sh = t["legs"][0]["shape"]; pts = points(sh)
            print("  ROUTE", name, "time", t["summary"]["time"], "cost", t["summary"].get("cost"), "km", t["summary"]["length"], "points", len(pts), pts[:3], pts[-3:])
            for wn, wp in (("A", A), ("B", B)):
                if len(pts) < 2: continue
                st, r2 = ask(wp, "/trace_attributes", {"encoded_polyline": sh, "costing": q["costing"], "shape_match": "edge_walk"})
                if st != 200: print("    WALK by", wn, st, json.dumps(r2)[:160]); continue
                es = r2["edges"]; brief = [(e.get("way_id"), round(e.get("length", 0), 3)) for e in es]
                print("    WALK by", wn, len(es), "edges", brief[:4], "...", brief[-4:])
        for name, port in (("A", A), ("B", B)):
            for k, place in enumerate(("from", "to")):
                loc = dict((src, dst)[k]); loc.update({"minimum_inbound_reachability": 0} if k == 0 else {"minimum_outbound_reachability": 0})
                loc.update({"minimum_outbound_reachability": 50} if k == 0 else {"minimum_inbound_reachability": 50})
                st, r = ask(port, "/locate", {"locations": [loc], "costing": q["costing"], "verbose": True})
                for e in ((r[0].get("edges") or [])[:8] if st == 200 else []):
                    print("  PLACE", name, place, e["edge_info"].get("way_id"), "at", round(e["percent_along"], 5), "m", round(e.get("distance", 0), 2), "reach", e.get("outbound_reach"), e.get("inbound_reach"), "len", e["edge"].get("geo_attributes", {}).get("length"), "point", e.get("correlated_lat"), e.get("correlated_lon"), e.get("side_of_street"), "dest", e["edge"].get("destination_only"))
