"""Ask both servers for routes over streets with the same incidents.

    incidents.py MAPS.json VALHALLA.json PROTO_DIR
"""
import copy, json, math, os, random, re, struct, subprocess, sys, tarfile, io, time, urllib.request, urllib.error
import compare as c

maps, base, proto = sys.argv[1:4]
m = copy.deepcopy(next(m for m in json.load(open(maps)) if m["suite"] == "incidents" and m["number"] == 0))
m["options"] = {}
folder = os.path.abspath("inc"); os.makedirs(folder + "/incidents", exist_ok=True)
open(folder + "/map.pbf", "wb").write(c.osm(m))
config = c.settings(m, json.load(open(base)), folder, 21000, False, "")
config["mjolnir"].update(traffic_extract=folder + "/traffic.tar", incident_dir=folder + "/incidents", incident_log="", incident_max_loading_latency=30)
json.dump(config, open(folder + "/0.json", "w"))
other = copy.deepcopy(config); other["httpd"]["service"]["listen"] = "tcp://127.0.0.1:21001"
json.dump(other, open(folder + "/1.json", "w"))
def run(*args, **more):
    done = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120, **more)
    if done.returncode: sys.exit(f"{args[0]} failed: {done.stdout.decode(errors='replace')[-800:]}")
    return done.stdout
run("valhalla_build_tiles", "-c", folder + "/1.json", folder + "/map.pbf")
run("zr", "--config", folder + "/0.json", "build", folder + "/map.pbf", "--output", folder + "/graph", "--work-dir", folder + "/work", "--threads", "1")

# Mark every street as one with incidents.
tiles = {}
with tarfile.open(folder + "/traffic.tar", "w", format=tarfile.USTAR_FORMAT) as tar:
    for path, _, files in os.walk(folder + "/tiles"):
        for name in files:
            if not name.endswith(".gph"): continue
            raw = open(os.path.join(path, name), "rb").read(64)
            graph_id = struct.unpack_from("<Q", raw)[0] & (1 << 46) - 1
            edges = struct.unpack_from("<Q", raw, 40)[0] >> 21 & (1 << 21) - 1
            inner = os.path.relpath(os.path.join(path, name), folder + "/tiles")
            body = struct.pack("<QQIIII", graph_id, int(time.time()), edges, 3, 0, 0) + struct.pack("<Q", 1 << 62) * edges
            info = tarfile.TarInfo(inner); info.size = len(body); tar.addfile(info, io.BytesIO(body))
            tiles[graph_id & (1 << 25) - 1] = inner[:-4] + ".pbf"
            print("TILE", inner, "edges", edges)

used = sorted({x for w in m["ways"] for x in w}); node_ids = {x: i + 1 for i, x in enumerate(used)}
way_ids = {w: len(used) + 1 + i for i, w in enumerate(sorted(m["ways"]))}
streets = {}
for way in m["ways"]:
    for a, b in zip(way, way[1:]):
        streets[a + b] = f"{way_ids[way]},{node_ids[a]},{node_ids[b]},forward"
        streets[b + a] = f"{way_ids[way]},{node_ids[b]},{node_ids[a]},reverse"

def serve(which):
    command = ["zr", "--config", folder + "/0.json", "serve"] if which == 0 else ["valhalla_service", folder + "/1.json", "1"]
    server = c.Server(command, 21000 + which, folder + f"/{which}.log")
    if not server.ready(): sys.exit("no server: " + open(folder + f"/{which}.log", errors="replace").read()[-900:])
    return server

def bearing(a, b):
    (x, y), (p, q) = m["places"][a], m["places"][b]
    return math.degrees(math.atan2((p - x) * math.cos(math.radians(y)), q - y)) % 360

server = serve(1); ids = {}
for name in streets:
    a, b = name; (x, y), (p, q) = m["places"][a], m["places"][b]
    status, found = server.ask("locate", {"locations": [{"lon": (x + p) / 2, "lat": (y + q) / 2}], "costing": "auto", "verbose": True})
    for edge in found[0]["edges"]:
        if abs((edge["heading"] - bearing(a, b) + 180) % 360 - 180) < 20: ids[name] = edge["edge_id"]
server.stop()
print("STREETS", len(streets), "found", len(ids))

field = c.field
def real(number, value): return c.varint(number << 3 | 5) + struct.pack("<f", value)
TYPES = "accident congestion construction disabled_vehicle lane_restriction mass_transit miscellaneous other_news planned_event road_closure road_hazard weather".split()
IMPACTS = "unknown critical major minor low".split()

def message(row):
    out = field(1, TYPES.index(row["type"])) if TYPES.index(row["type"]) else b""
    if row.get("alertc_codes"): out += field(2, b"".join(c.varint(x) for x in row["alertc_codes"]))
    for number, key in ((3, "description"), (4, "sub_type"), (5, "sub_type_description")):
        if row.get(key): out += field(number, row[key].encode())
    for number, key in ((6, "start_time"), (7, "end_time")):
        if row.get(key): out += field(number, row[key])
    if IMPACTS.index(row.get("impact", "unknown")): out += field(9, IMPACTS.index(row["impact"]))
    if row.get("road_closed"): out += field(10, 1)
    if "congestion" in row: out += field(11, field(1, row["congestion"]))
    for lane in row.get("lanes_blocked", []): out += field(12, lane.encode())
    if row.get("creation_time"): out += field(13, row["creation_time"])
    for number, key in ((14, "long_description"), (15, "clear_lanes")):
        if row.get(key): out += field(number, row[key].encode())
    for number, key in ((16, "num_lanes_blocked"), (17, "length")):
        if row.get(key): out += field(number, row[key])
    if "display_ll" in row: out += field(18, c.varint(1 << 3 | 1) + struct.pack("<d", row["display_ll"]["lat"]) + c.varint(2 << 3 | 1) + struct.pack("<d", row["display_ll"]["lon"]))
    return out + field(128, row["id"])

def give(rows):
    with open(folder + "/rows.jsonl", "w") as f:
        for row in rows:
            own = {k: v for k, v in row.items() if k != "places"}
            own["locations"] = [{"edge_key": streets[s], "begin": b, "end": e} for s, b, e in row["places"]]
            f.write(json.dumps(own) + "\n")
    said = run("zr", "traffic", "incidents", folder + "/graph", folder + "/rows.jsonl")
    for tile, inner in tiles.items():
        path = folder + "/incidents/" + inner; os.makedirs(os.path.dirname(path), exist_ok=True)
        here = [(ids[s]["id"], b, i, e) for i, row in enumerate(rows) for s, b, e in row["places"] if ids[s]["level"] | ids[s]["tile_id"] << 3 == tile]
        out = b"".join(field(1, field(1, edge) + real(2, b) + real(3, e) + field(4, i)) for edge, b, i, e in sorted(here))
        out += b"".join(field(2, message(row)) for row in rows)
        if here: open(path, "wb").write(out)
        elif os.path.exists(path): os.remove(path)
    return said

def raw(server, body):
    request = urllib.request.Request(f"http://127.0.0.1:{server.port}/route", data=body, headers={"Content-Type": "application/x-protobuf"})
    try: return urllib.request.urlopen(request, timeout=30).read()
    except urllib.error.HTTPError as error: return error.read()

def protoc(*args, data): return subprocess.run(["protoc", "-I", proto, *args, "api.proto"], input=data, stdout=subprocess.PIPE, check=True).stdout

def blocks(text):
    """The incidents of each leg in the text of a message."""
    out, inside, depth, legs = [], None, 0, 0
    for line in text.split("\n"):
        s = line.strip()
        if s.startswith("legs {"): out.append([])
        if inside is None and s == "incidents {": inside, depth = [], 0
        if inside is not None:
            inside.append(s); depth += s.endswith("{") - (s == "}")
            if depth == 0: out[-1].append("\n".join(inside)); inside = None
    return out

down = ["C", "H"]
cases = [
    (["C", "B"], [["CB", .25, .75, 1234]]), (["C", "B"], [["CB", 0, 1, 1234]]), (["C", "B"], [["CB", 0, .5, 1234]]), (["C", "B"], [["CB", .5, 1, 1234]]),
    (down, [["CB", .5, 1, 1234], ["BE", 0, 1, 8888], ["EH", 0, .5, 5555]]),
    (down, [["CB", .25, .4, 123], ["CB", .5, 1, 456], ["BE", 0, 1, 456], ["EH", 0, .5, 456], ["EH", .75, .9, 789]]),
    (down, [["CB", .25, .75, 123], ["CB", .5, 1, 456], ["BE", 0, 1, 456], ["EH", 0, .5, 456], ["EH", .25, .9, 789]]),
    (["C", "B", "E", "H"], [["CB", .25, .75, 123], ["CB", .5, 1, 456], ["BE", 0, 1, 456], ["BE", 0, 1, 789], ["EH", 0, .5, 456], ["EH", 0, .9, 789]]),
    (["1", "9"], [["CB", .25, .75, 123], ["HI", .25, .75, 456]]), (["1", "9"], [["CB", .1, .2, 123], ["HI", .6, .7, 456]]),
    (["C", "B"], [["CB", .25, .25, 123]]), (down, [["CB", 0, 0, 123]]), (["C", "B"], [["CB", 1, 1, 123]]),
    (down, [["CB", .5, .5, 123], ["CB", .5, .5, 456], ["BE", 1, 1, 789], ["BE", 1, 1, 987], ["EH", .9, .9, 654], ["EH", .9, .9, 321]]),
]
rng = random.Random(202)
full = dict(type="construction", impact="major", description="Ünal's \"bridge\"", long_description="Works on the bridge", sub_type="BRIDGE_WORK", sub_type_description="bridge works",
    alertc_codes=[701, 803], start_time=1700000000, end_time=1893456000, creation_time=1690000000, road_closed=True, congestion=42, lanes_blocked=["LEFT", "LEFT_CENTER"],
    clear_lanes="many lanes are clear", num_lanes_blocked=2, length=1337, display_ll={"lat": 49.0011, "lon": -111.9422})
names = sorted(streets)
for _ in range(60):
    stops = rng.sample([x for x in m["places"] if x not in "z"], rng.choice([2, 2, 3]))
    places = []
    for i in range(rng.randint(3, 25)):
        a, b = sorted((rng.choice([0, 1, .5, rng.random()]), rng.choice([0, 1, .5, rng.random()])))
        places.append([rng.choice(names), a, b, rng.randint(1, 8)])
    cases.append((stops, places))
def near(value):
    # /locate of Valhalla has three decimals
    if isinstance(value, float): return round(value, 3)
    if isinstance(value, list): return [near(v) for v in value]
    return {k: near(v) for k, v in value.items()} if isinstance(value, dict) else value

same = dict.fromkeys(("osrm", "pbf", "locate"), 0); held = dict.fromkeys(same, 0); wrong = 0
for nth, (stops, places) in enumerate(cases):
    rows = {}
    for s, b, e, i in places:
        kind = TYPES[(i + nth) % 12]
        row = rows.setdefault(i, {**(full if i % 2 else {}), "id": i if i % 3 else (1 << 63) + i, "type": kind, "impact": IMPACTS[(i + nth) % 5], "places": []})
        # Valhalla takes one place of an incident on each street.
        if s not in [p[0] for p in row["places"]]: row["places"].append((s, b, e))
    give(list(rows.values()))
    servers = [serve(0), serve(1)]
    at = [{"lon": m["places"][x][0], "lat": m["places"][x][1]} for x in stops]
    answers = [s.ask("route", {"locations": at, "costing": "auto", "format": "osrm", "filters": {"action": "include", "attributes": ["incidents"]}}) for s in servers]
    # Only the one place matters, as with the other maps.
    lists = [[leg.get("incidents", []) for leg in a[1].get("routes", [{}])[0].get("legs", [])] if a[0] == 200 else a for a in answers]
    text = "options { costing_type: auto_ format: pbf filter_action: include filter_attributes: 'incidents' pbf_field_selector { trip: true } " + " ".join(f"locations {{ ll {{ lng: {p['lon']} lat: {p['lat']} }} }}" for p in at) + " }"
    body = protoc("--encode=valhalla.Api", data=text.encode())
    parsed = [blocks(protoc("--decode=valhalla.Api", data=raw(s, body)).decode()) for s in servers]
    spots = [{"lon": (m["places"][s[0]][0] + m["places"][s[1]][0]) / 2, "lat": (m["places"][s[0]][1] + m["places"][s[1]][1]) / 2} for s in names[::2]]
    located = [sorted(json.dumps([e.get("heading"), near(e.get("incidents") or [])], sort_keys=True) for one in (s.ask("locate", {"locations": spots, "costing": "auto", "verbose": True})[1] or []) for e in one["edges"]) for s in servers]
    for kind, (x, y) in (("osrm", lists), ("pbf", parsed), ("locate", located)):
        held[kind] += len([i for leg in y for i in leg]) if kind != "locate" else sum('"id"' in e for e in y)
        if x == y: same[kind] += 1
        else:
            wrong += 1
            if wrong <= 12: print("CASE", nth, kind, stops, "\n  ours    ", str(x)[:1500], "\n  Valhalla", str(y)[:1500])
    for s in servers: s.stop()
print("SAME", same, "of", len(cases), "cases; Valhalla's incidents in them:", held)
