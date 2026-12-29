# Asks both servers for the plain route of each matrix cell that they disagree on.
import collections, http.client, json, sys
corpus, ours, theirs = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
conns = {}
def ask(port, path, body):
    for _ in range(3):
        try:
            c = conns.setdefault(port, http.client.HTTPConnection("127.0.0.1", port, timeout=120))
            c.request("POST", path, body); r = c.getresponse(); t = r.read()
            return r.status, json.loads(t)
        except Exception as e:
            conns.pop(port, None); import time; time.sleep(1)
    return 0, {}
def close(a, b):
    if a is None or b is None: return a is b
    return abs(a - b) <= 5 or abs(a - b) <= 0.01 * max(a, b)
kinds = collections.Counter(); shown = collections.Counter(); cells = 0
for n, line in enumerate(open(corpus), 1):
    path, body = line.rstrip("\n").split("\t", 1); q = json.loads(body)
    a, b = ask(ours, path, body)[1], ask(theirs, path, body)[1]
    if "sources_to_targets" not in a or "sources_to_targets" not in b: kinds["no answer"] += 1; continue
    for i, (ra, rb) in enumerate(zip(a["sources_to_targets"], b["sources_to_targets"])):
        for j, (x, y) in enumerate(zip(ra, rb)):
            cells += 1
            ta, tb = x["time"], y["time"]
            if close(ta, tb): continue
            r = json.dumps({"locations": [q["sources"][i], q["targets"][j]], "costing": q["costing"], "directions_type": "none"})
            got = []
            for port in (ours, theirs):
                s, o = ask(port, "/route", r)
                got.append((o["trip"]["summary"]["time"], o["trip"]["summary"].get("cost")) if s == 200 else (None, None))
            (oa, ca), (ob, cb) = got
            kind = ("ours=" + ("route" if close(ta, oa) else "OTHER"), "theirs=" + ("route" if close(tb, ob) else "OTHER"), "routes " + ("agree" if close(oa, ob) else "cost alike" if ca and cb and abs(ca - cb) <= 0.01 * ca + 1 else "ours cheaper" if ca and cb and ca < cb else "theirs cheaper" if ca and cb else "one missing"))
            kinds[kind] += 1
            if shown[kind] < 6: shown[kind] += 1; print("CASE", n, i, j, "matrix", ta, tb, "route", oa, ob, "cost", ca, cb, x["distance"], y["distance"], r)
print("KINDS", corpus, ours, cells)
for k, v in kinds.most_common(): print("KIND", v, *k) if isinstance(k, tuple) else print("KIND", v, k)
