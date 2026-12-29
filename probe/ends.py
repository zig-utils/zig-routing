import http.client, json, time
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
cases = [((52.130715, 5.158145), (52.05616, 5.03581)), ((52.108939, 5.086788), (52.047729, 5.020898)), ((52.072129, 5.148258), (52.048721, 5.026639))]
for s, t in cases:
    locs = [{"lat": s[0], "lon": s[1]}, {"lat": t[0], "lon": t[1]}]
    print("CASE", locs); shapes = {}
    for name, port in (("own", 8004), ("same", 8003), ("levels", 8001), ("flat", 8002)):
        st, r = ask(port, "/route", {"locations": locs, "costing": "auto", "directions_type": "none"})
        if st != 200: print("  ROUTE", name, st, r); continue
        t0 = r["trip"]; sh = t0["legs"][0]["shape"]; p = points(sh); shapes[name] = sh
        print("  ROUTE", name, "time", t0["summary"]["time"], "cost", t0["summary"]["cost"], "km", t0["summary"]["length"], "n", len(p), p[0], p[-1])
    for name, sh in shapes.items():
        for wn, port in (("own", 8004), ("same", 8003), ("flat", 8002)):
            st, r = ask(port, "/trace_route", {"encoded_polyline": sh, "costing": "auto", "shape_match": "edge_walk", "directions_type": "none"})
            print("  WALK of", name, "by", wn, st, r["trip"]["summary"].get("cost") if st == 200 else str(r)[:120], r["trip"]["summary"]["time"] if st == 200 else "")
        st, r = ask(8004, "/trace_attributes", {"encoded_polyline": sh, "costing": "auto", "shape_match": "edge_walk"})
        if st == 200:
            es = r["edges"]
            print("  EDGES of", name, [(e.get("way_id"), round(e["length"], 3), e.get("use"), e["end_node"].get("elapsed_cost"), e["end_node"].get("elapsed_time")) for e in es[-7:]])
            print("  FIRST of", name, [(e.get("way_id"), round(e["length"], 3), e.get("use"), e["end_node"].get("elapsed_cost")) for e in es[:4]])
    for name, port in (("own", 8004), ("same", 8003), ("levels", 8001)):
        for k, l in enumerate(locs):
            st, r = ask(port, "/locate", {"locations": [l], "costing": "auto", "verbose": True})
            for e in (r[0].get("edges") or [])[:8] if st == 200 else []:
                print("  PLACE", name, ["from", "to"][k], e["edge_info"].get("way_id"), "at", round(e["percent_along"], 5), "m", round(e.get("distance", 0), 3), "reach", e.get("outbound_reach"), e.get("inbound_reach"), "point", e.get("correlated_lat"), e.get("correlated_lon"), e.get("side_of_street"), "dest", e["edge"].get("destination_only"), "use", e["edge"].get("classification"))
