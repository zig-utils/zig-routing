#!/usr/bin/env python3
"""Build every map of Valhalla's gurka tests with both engines and compare.

    compare.py MAPS.json VALHALLA.json OUT.json [--jobs N] [--only SUITE,...]
               [--timezones TZ.sqlite --rules RULES.ztz]

MAPS.json comes from extract.py and VALHALLA.json from valhalla_build_config.
`valhalla_build_tiles`, `valhalla_build_admins`, `valhalla_service` and `zr`
have to be on the PATH. Each map answers the requests of its own test and
routes between its places by car, truck, bicycle and on foot.

Opening hours need to know the time zone. TZ.sqlite comes from
`valhalla_build_timezones`, and RULES.ztz is in src/graph/timezones. The
program `spatialite` has to be on the PATH to look up the zone of a map, which
our build then uses for all of it.
"""

import argparse
import collections
import concurrent.futures
import copy
import json
import math
import os
import random
import re
import shutil
import signal
import struct
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
import zlib

PAIRS = {"auto": 30, "truck": 15, "bicycle": 30, "pedestrian": 30, "motorcycle": 6, "taxi": 6, "bus": 6, "motor_scooter": 6}


# An OSM file with one block, as build_pbf of gurka.cc writes it.


def varint(n):
    n &= (1 << 64) - 1
    out = bytearray()
    while n > 127:
        out.append(n & 127 | 128)
        n >>= 7
    out.append(n)
    return bytes(out)


def zigzag(n):
    return varint(n << 1 if n >= 0 else (-n << 1) - 1)


def field(number, value):
    if isinstance(value, int):
        return varint(number << 3) + varint(value)
    return varint(number << 3 | 2) + varint(len(value)) + value


def signed(number, value):
    return varint(number << 3) + zigzag(value)


def osm(m):
    strings, index = [b""], {"": 0}

    def text(s):
        if s not in index:
            index[s] = len(strings)
            strings.append(s.encode())
        return index[s]

    def tags(pairs):
        return field(2, b"".join(varint(text(k)) for k, _ in pairs)) + field(3, b"".join(varint(text(v)) for _, v in pairs)) if pairs else b""

    used = {c for way in m["ways"] for c in way} | {c for node in m["nodes"] for c in node}
    used |= {ref for r in m["relations"] for kind, ref, _ in r["members"] if kind == "node_member"}
    at, taken = 0, set()

    def number(own):
        nonlocal at
        if own.get("osm_id", "").isdigit():
            return int(own["osm_id"])
        at += 1
        while at in taken:
            at += 1
        taken.add(at)
        return at

    nodes, ways, relations, node_ids, way_ids = [], [], [], {}, {}
    for label in sorted(m["places"]):
        if label not in used:
            continue
        own = m["nodes"].get(label, {})
        node_ids[label] = number(own)
        lon, lat = m["places"][label]
        pairs = ([] if "name" in own else [("name", label)]) + sorted(own.items())
        nodes.append((node_ids[label], signed(1, node_ids[label]) + tags(pairs) + signed(8, round(lat * 1e7)) + signed(9, round(lon * 1e7))))
    for name, own in sorted(m["ways"].items()):
        way_ids[name] = number(own)
        refs, before = b"", 0
        for label in name:
            refs += zigzag(node_ids[label] - before)
            before = node_ids[label]
        pairs = ([] if "name" in own else [("name", name)]) + sorted(own.items())
        ways.append((way_ids[name], field(1, way_ids[name]) + tags(pairs) + field(8, refs)))
    for relation in m["relations"]:
        roles, refs, kinds, before = b"", b"", b"", 0
        for kind, ref, role in relation["members"]:
            found = (node_ids if kind == "node_member" else way_ids)[ref]
            roles += varint(text(role))
            refs += zigzag(found - before)
            before = found
            kinds += varint(0 if kind == "node_member" else 1)
        relations.append((at, field(1, at) + tags(list(relation["tags"].items())) + field(8, roles) + field(9, refs) + field(10, kinds)))
        at += 1
    groups = b""
    for kind, objects in ((1, nodes), (3, ways), (4, relations)):
        if objects:
            groups += field(2, b"".join(field(kind, body) for _, body in sorted(objects)))
    block = field(1, b"".join(field(1, s) for s in strings)) + groups

    def blob(kind, body):
        packed = field(2, len(body)) + field(3, zlib.compress(body))
        head = field(1, kind) + field(3, len(packed))
        return struct.pack(">I", len(head)) + head + packed

    return blob(b"OSMHeader", field(4, b"OsmSchema-V0.6") + field(4, b"DenseNodes")) + blob(b"OSMData", block)


# Both engines on one map.


class Server:
    def __init__(self, command, port, log):
        self.port = port
        self.log = open(log, "ab")
        self.process = subprocess.Popen(command, stdout=self.log, stderr=self.log, start_new_session=True)

    def ready(self):
        for _ in range(200):
            if self.process.poll() is not None:
                return False
            try:
                urllib.request.urlopen(f"http://127.0.0.1:{self.port}/status", timeout=5).read()
                return True
            except urllib.error.HTTPError:
                return True
            except OSError:
                time.sleep(0.05)
        return False

    def ask(self, action, body):
        request = urllib.request.Request(f"http://127.0.0.1:{self.port}/{action}", data=json.dumps(body).encode())
        try:
            with urllib.request.urlopen(request, timeout=30) as answer:
                return answer.status, json.loads(answer.read())
        except urllib.error.HTTPError as error:
            raw = error.read()
            try:
                return error.code, json.loads(raw)
            except ValueError:
                return error.code, {}
        except (OSError, ValueError) as error:
            return 0, {"error": str(error)}

    def stop(self):
        try:
            os.killpg(self.process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        self.process.wait()
        self.log.close()


def pb_parts(raw):
    """The fields of a protobuf message."""
    i, out = 0, []

    def number():
        nonlocal i
        value = shift = 0
        while True:
            byte = raw[i]
            i += 1
            value |= (byte & 127) << shift
            shift += 7
            if byte < 128:
                return value

    while i < len(raw):
        key = number()
        kind = key & 7
        if kind == 0:
            value = number()
        elif kind == 1:
            value = struct.unpack("<d", raw[i : i + 8])[0]
            i += 8
        elif kind == 5:
            value = struct.unpack("<f", raw[i : i + 4])[0]
            i += 4
        else:
            size = number()
            value = raw[i : i + size]
            i += size
        out.append((key >> 3, value))
    return out


def pb_one(raw, number, default=b""):
    return next((v for n, v in pb_parts(raw) if n == number), default)


KINDS = {"bicycle": 1, "bus": 2, "motor_scooter": 3, "pedestrian": 5, "truck": 7, "motorcycle": 8, "taxi": 9, "auto": 10}


def pb_steps(server, body):
    """What each street of a route and the turn into it cost."""
    raw = field(4, 3) + field(8, 1) + field(12, KINDS[body["costing"]]) + field(52, field(2, 1))
    for place in body["locations"]:
        point = b"".join(varint(n << 3 | 1) + struct.pack("<d", v) for n, v in ((1, place["lat"]), (2, place["lon"])))
        raw += field(14, field(1, point))
    request = urllib.request.Request(f"http://127.0.0.1:{server.port}/route", data=field(1, raw), headers={"Content-Type": "application/x-protobuf"})
    try:
        with urllib.request.urlopen(request, timeout=30) as answer:
            trip = pb_one(answer.read(), 2)
    except urllib.error.HTTPError as error:
        return [str(error.read()[:120])]
    out = []
    for n, route in pb_parts(trip):
        if n != 1:
            continue
        for m, leg in pb_parts(route):
            if m != 1:
                continue
            for k, node in pb_parts(leg):
                if k != 6:
                    continue
                edge, cost = pb_one(node, 1), pb_one(node, 12)
                gone, turn = pb_one(cost, 1), pb_one(cost, 2)
                names = "/".join(pb_one(v, 1).decode() if isinstance(pb_one(v, 1), bytes) else "?" for a, v in pb_parts(edge) if a == 1)
                out.append([names, round(pb_one(edge, 2, 0) * 1000), round(pb_one(edge, 3, 0), 1), round(pb_one(turn, 2, 0.0), 2), round(pb_one(turn, 1, 0.0), 2), round(pb_one(gone, 2, 0.0), 2), round(pb_one(gone, 1, 0.0), 2)])
        break
    return out


def like(before, value):
    """An option of a test, which is text, as the kind of value the setting has."""
    text = str(value).lower()
    if text in ("true", "false"):
        return text == "true"
    if isinstance(before, bool) and text in ("0", "1"):
        return text == "1"
    if re.fullmatch(r"-?\d+", text):
        return int(text)
    if re.fullmatch(r"-?\d*\.\d+", text):
        return float(text)
    return value


def zone_of(m, timezones):
    """The time zone at the middle of a map, or None on the high seas."""
    x, y = (sum(place[i] for place in m["places"].values()) / len(m["places"]) for i in (0, 1))
    query = f"SELECT TZID FROM tz_world WHERE ST_Contains(geom, MakePoint({x}, {y}, 4326)) LIMIT 1;"
    done = subprocess.run(["spatialite", timezones, query], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120, check=True)
    return done.stdout.decode().strip().strip("'\"") or None


def zone_file(m, name):
    """A GeoJSON file in which one zone covers the map."""
    xs, ys = ([place[i] for place in m["places"].values()] for i in (0, 1))
    west, east, south, north = min(xs) - 0.5, max(xs) + 0.5, max(min(ys) - 0.5, -90), min(max(ys) + 0.5, 90)
    ring = [[west, south], [east, south], [east, north], [west, north], [west, south]]
    return {"type": "FeatureCollection", "features": [{"type": "Feature", "properties": {"tzid": name}, "geometry": {"type": "Polygon", "coordinates": [ring]}}]}


def settings(m, base, folder, port, admins, timezones):
    config = copy.deepcopy(base)
    text = json.dumps(config).replace("ipc:///tmp/", f"ipc://{folder}/")
    config = json.loads(text)
    config["httpd"]["service"]["listen"] = f"tcp://127.0.0.1:{port}"
    build = config["mjolnir"]
    build.update(tile_dir=f"{folder}/tiles", tile_extract="", admin=f"{folder}/admin.sqlite", timezone=timezones, concurrency=1, traffic_extract="")
    build.setdefault("data_processing", {})["use_admin_db"] = admins
    config.setdefault("additional_data", {}).pop("elevation", None)
    for key, value in m["options"].items():
        *path, last = key.split(".")
        inner = config
        for part in path:
            inner = inner.setdefault(part, {})
        inner[last] = like(inner.get(last), value)
    config["zig_routing"] = {"bundle_path": f"{folder}/graph", "threads": 1}
    return config


def requests(m, rng):
    for action, body in m["requests"]:
        yield "own", action, body
    on_ways = sorted({c for way in m["ways"] for c in way})
    pairs = [(a, b) for a in on_ways for b in on_ways if a != b]
    for costing, count in PAIRS.items():
        for a, b in rng.sample(pairs, min(count, len(pairs))):
            stops = [{"lon": m["places"][c][0], "lat": m["places"][c][1]} for c in (a, b)]
            yield f"{a} to {b}", "route", {"locations": stops, "costing": costing}


# What a graph numbers or stores in its own way.
OWN = {"edge_id", "node_id", "id", "tile_id", "value", "end_node", "local_edge_index", "opp_local_index", "way_id", "osm_id", "last_updated"}


def flat(value, at=""):
    if isinstance(value, dict):
        for key, inner in value.items():
            if key not in OWN:
                yield from flat(inner, f"{at}.{key}" if at else key)
    elif isinstance(value, float) or isinstance(value, int) and not isinstance(value, bool):
        yield at, round(float(value), 2)
    else:
        yield at, json.dumps(value, sort_keys=True)


def streets(answer):
    """The streets and the junction that /locate found at a place."""
    out = {}
    for found in answer or []:
        for edge in found.get("edges") or []:
            info = edge.get("edge_info", {})
            key = f"street {info.get('way_id')} {info.get('shape', '')} {edge.get('edge', {}).get('forward')}"
            out[key] = dict(flat({"info": info, "edge": edge.get("edge", {}), "access": edge.get("access_restrictions")}))
        for node in found.get("nodes") or []:
            out[f"junction {round(node.get('lon', 0), 5)} {round(node.get('lat', 0), 5)}"] = dict(flat(node))
    return out


def close(a, b, share, least):
    return a is not None and b is not None and abs(a - b) <= max(least, share * abs(b))


def metres(a, b):
    return math.hypot((a[0] - b[0]) * math.cos(math.radians(a[1])), a[1] - b[1]) * 111_195


def first_point(shape):
    """Where a line in polyline6 begins."""
    out, i = [], 0
    for _ in range(2):
        value = shift = 0
        while True:
            byte = ord(shape[i]) - 63
            i += 1
            value |= (byte & 31) << shift
            shift += 5
            if byte < 32:
                break
        out.append((~(value >> 1) if value & 1 else value >> 1) / 1e6)
    return out[1], out[0]


# Where a request asks for something that says little about the routes.
FAR = 50
SHORT = 10
WALK = 100


def asks_little(body, ours, theirs):
    """Why a different cost or status is no surprise, if there is a reason."""
    trips = [answer[1]["trip"] for answer in (ours, theirs) if answer[0] == 200 and "trip" in answer[1]]
    if body.get("costing") == "pedestrian" and len(trips) == 1 and trips[0]["summary"]["length"] > WALK:
        # Ours holds for the trip, Valhalla's for each half of the search.
        return "walking limit"
    for trip in trips:
        for leg, place in zip(trip["legs"], body["locations"]):
            # The score of a place counts in the cost.
            if metres((place["lon"], place["lat"]), first_point(leg["shape"])) > FAR:
                return "far from a street"
            if leg["summary"]["length"] * 1000 <= SHORT:
                return "a few metres"
    return None


def differences(action, body, ours, theirs):
    """What differs, the most important first. A known reason goes ahead."""
    found = answers(action, ours, theirs)
    if action == "route" and found and found[0][0] in ("status", "cheaper", "dearer"):
        reason = asks_little(body, ours, theirs)
        if reason:
            return [(reason, *found[0][1:]), *found]
    return found


def answers(action, ours, theirs):
    if ours[0] != theirs[0] or ours[0] != 200:
        codes = [answer[1].get("error_code") if isinstance(answer[1], dict) else None for answer in (ours, theirs)]
        return [] if ours[0] == theirs[0] and codes[0] == codes[1] else [("status", f"{ours[0]} {codes[0]}", f"{theirs[0]} {codes[1]}")]
    a, b = ours[1], theirs[1]
    if action == "trace_attributes":
        x, y = ([[e.get("names"), round(e.get("length", 0), 3)] for e in t.get("edges", [])] for t in (a, b))
        return [] if x == y else [("edges", x, y)]
    if action not in ("route", "trace_route") or "trip" not in a or "trip" not in b:
        return []
    p, q = a["trip"]["summary"].get("cost"), b["trip"]["summary"].get("cost")
    lines = [[leg.get("shape") for leg in t["trip"]["legs"]] for t in (a, b)]
    out = []
    if not close(p, q, 1e-4, 0.3):
        out.append(("cheaper" if p < q else "dearer", p, q))
    if lines[0] != lines[1]:
        if not out:
            return [("tie", p, q)]
        return out + [("streets", *([m.get("street_names") for leg in t["trip"]["legs"] for m in leg.get("maneuvers", [])] for t in (a, b)))]
    if not close(a["trip"]["summary"]["time"], b["trip"]["summary"]["time"], 0.01, 1):
        out.append(("time", a["trip"]["summary"]["time"], b["trip"]["summary"]["time"]))
    for x, y in zip(a["trip"]["legs"], b["trip"]["legs"]):
        x, y = x.get("maneuvers", []), y.get("maneuvers", [])
        if [m["type"] for m in x] != [m["type"] for m in y]:
            out.append(("maneuvers", [m["instruction"] for m in x], [m["instruction"] for m in y]))
            continue
        for m, n in zip(x, y):
            for key in sorted(set(m) | set(n)):
                if key in ("time", "cost", "length"):
                    if not close(m.get(key), n.get(key), 0.01, 0.01 if key == "length" else 1):
                        out.append((key, m.get(key), n.get(key)))
                elif m.get(key) != n.get(key):
                    out.append((key, m.get(key), n.get(key)))
    return out


def compare(m, base, port, root, timezones, rules):
    folder = tempfile.mkdtemp(prefix="g", dir=root)
    name = f"{m['suite']}/{m['number']}"
    out = {"map": name, "asked": 0, "same": 0, "different": [], "stored": []}
    servers = []
    try:
        open(f"{folder}/map.pbf", "wb").write(osm(m))
        admins = any(r["tags"].get("boundary") == "administrative" for r in m["relations"])
        for side in range(2):
            json.dump(settings(m, base, folder, port + side, admins, timezones), open(f"{folder}/{side}.json", "w"))
        steps = [["valhalla_build_tiles", "-c", f"{folder}/1.json", f"{folder}/map.pbf"]]
        if admins:
            steps.insert(0, ["valhalla_build_admins", "-c", f"{folder}/1.json", f"{folder}/map.pbf"])
        steps.append(["zr", "--config", f"{folder}/0.json", "build", f"{folder}/map.pbf", "--output", f"{folder}/graph", "--work-dir", f"{folder}/work", "--threads", "1"])
        zone = zone_of(m, timezones) if timezones else None
        if zone:
            json.dump(zone_file(m, zone), open(f"{folder}/zone.json", "w"))
            steps[-1] += ["--timezones", f"{folder}/zone.json", "--timezone-rules", rules]
        for step in steps:
            done = subprocess.run(step, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
            if done.returncode:
                out["failed"] = [step[0], done.stdout.decode(errors="replace")[-300:]]
                return out
        servers = [
            Server(["zr", "--config", f"{folder}/0.json", "serve"], port, f"{folder}/0.log"),
            Server(["valhalla_service", f"{folder}/1.json", "1"], port + 1, f"{folder}/1.log"),
        ]
        for server in servers:
            if not server.ready():
                out["failed"] = ["serve " + str(server.port - port), open(f"{folder}/{server.port - port}.log", errors="replace").read()[-300:]]
                return out
        used = sorted({c for way in m["ways"] for c in way})
        spots = [{"lon": m["places"][c][0], "lat": m["places"][c][1]} for c in used]
        for costing in ("auto", "bicycle", "pedestrian"):
            body = {"locations": spots, "costing": costing, "verbose": True}
            ours, theirs = (server.ask("locate", body) for server in servers)
            if ours[0] != 200 or theirs[0] != 200:
                out["stored"].append([costing, "status", ours[0], theirs[0]])
                continue
            x, y = streets(ours[1]), streets(theirs[1])
            for key in sorted(set(x) | set(y)):
                if key not in x or key not in y:
                    out["stored"].append([key, "missing", "ours" if key not in x else "Valhalla", costing])
                    continue
                for name in sorted(set(x[key]) | set(y[key])):
                    if x[key].get(name) != y[key].get(name):
                        out["stored"].append([key, name, x[key].get(name), y[key].get(name)])
        for label, action, body in requests(m, random.Random(name)):
            costing = body.get("costing")
            if costing in PAIRS and action == "route":
                body = copy.deepcopy(body)
                body.setdefault("costing_options", {}).setdefault(costing, {}).setdefault("disable_hierarchy_pruning", True)
            ours, theirs = (server.ask(action, body) for server in servers)
            out["asked"] += 1
            if theirs[0] == 0:
                # It crashes on some requests.
                servers[1].stop()
                servers[1] = Server(["valhalla_service", f"{folder}/1.json", "1"], port + 1, f"{folder}/1.log")
                servers[1].ready()
                out["different"].append([label, action, costing, [["no answer", ours[0], theirs[1].get("error")]], body])
                continue
            found = differences(action, body, ours, theirs)
            if found:
                row = [label, action, costing, found[:6], body]
                if action == "route" and label != "own" and costing in KINDS and found[0][0] in ("cheaper", "dearer", "maneuvers", "time"):
                    row.append([pb_steps(server, body) for server in servers])
                    row.append([[m["instruction"] for leg in answer[1]["trip"]["legs"] for m in leg.get("maneuvers", [])] for answer in (ours, theirs)])
                out["different"].append(row)
            else:
                out["same"] += 1
        return out
    except Exception as error:  # noqa: BLE001 - one map must not end the others
        out["failed"] = [type(error).__name__, str(error)[:300]]
        return out
    finally:
        for server in servers:
            server.stop()
        shutil.rmtree(folder, ignore_errors=True)


def main():
    options = argparse.ArgumentParser()
    options.add_argument("maps")
    options.add_argument("base")
    options.add_argument("out")
    options.add_argument("--jobs", type=int, default=4)
    options.add_argument("--only", default="")
    options.add_argument("--timezones", default="")
    options.add_argument("--rules", default="")
    args = options.parse_args()
    if bool(args.timezones) != bool(args.rules):
        options.error("--timezones and --rules belong together")
    only = set(filter(None, args.only.split(",")))
    maps = [m for m in json.load(open(args.maps)) if not only or m["suite"] in only]
    base = json.load(open(args.base))
    root = tempfile.mkdtemp(prefix="gurka")
    ports = [21000 + 2 * i for i in range(args.jobs)]
    results = []

    def work(m):
        port = ports.pop()
        try:
            return compare(m, base, port, root, args.timezones, args.rules)
        finally:
            ports.append(port)

    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        for result in pool.map(work, maps):
            results.append(result)
    shutil.rmtree(root, ignore_errors=True)
    json.dump(results, open(args.out, "w"))
    kinds, shown, suites = collections.Counter(), collections.Counter(), collections.defaultdict(collections.Counter)
    for r in results:
        suite = r["map"].split("/")[0]
        suites[suite]["maps"] += 1
        suites[suite]["asked"] += r["asked"]
        suites[suite]["same"] += r["same"]
        if "failed" in r:
            suites[suite]["not built"] += 1
            print("FAILED", r["map"], *r["failed"])
        for label, action, costing, found, *_ in r["different"]:
            for kind, ours, theirs in found[:2]:
                shown[kind, suite] += 1
                if shown[kind, suite] <= 2:
                    print("DIFFERENT", kind, r["map"], label, action, costing, "| ours", str(ours)[:170], "| Valhalla", str(theirs)[:170])
        for _, _, _, found, *_ in r["different"]:
            kinds[found[0][0]] += 1
            suites[suite][found[0][0]] += 1
    stored, places = collections.Counter(), collections.defaultdict(list)
    for r in results:
        for street, name, ours, theirs in r["stored"]:
            stored[name, str(ours)[:40], str(theirs)[:40]] += 1
            if r["map"] not in places[name, str(ours)[:40], str(theirs)[:40]]:
                places[name, str(ours)[:40], str(theirs)[:40]].append(r["map"])
    for (name, ours, theirs), count in stored.most_common(300):
        print("STORED", count, name, "| ours", ours, "| Valhalla", theirs, "|", *places[name, ours, theirs][:4])
    for suite, counts in sorted(suites.items()):
        print("SUITE", suite, dict(counts))
    print("TOTAL", len(results), "maps", sum(r["asked"] for r in results), "requests", sum(r["same"] for r in results), "the same,", dict(kinds.most_common()))


if __name__ == "__main__":
    main()
