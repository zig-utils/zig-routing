#!/usr/bin/env python3
"""Write trace requests for `zr bench`, made from the routes of a corpus.

    trace-corpus.py http://127.0.0.1:8002 ROUTES.tsv OUT.tsv [--action trace_route] [--traces 500] [--every 1]

The server gives the routes. Along each, a trace has a point every so many
seconds, up to 75 metres beside the street, as upstream's tests make them."""
import argparse
import json
import random
import sys
import urllib.error
import urllib.request

from gps import decode, simulate, trace_points

parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("server")
parser.add_argument("routes")
parser.add_argument("out")
parser.add_argument("--action", default="trace_route")
parser.add_argument("--traces", type=int, default=500)
parser.add_argument("--every", type=int, default=1, help="seconds between two points")
parser.add_argument("--points", type=int, default=2000, help="no longer trace than this")
parser.add_argument("--metres", type=float, default=100000, help="no longer route than this")
parser.add_argument("--seed", type=int, default=527)
options = parser.parse_args()
rng = random.Random(options.seed)


def ask(action, request):
    query = urllib.request.Request(f"{options.server.rstrip('/')}/{action}", json.dumps(request).encode(), {"Content-Type": "application/json"})
    with urllib.request.urlopen(query, timeout=60) as answer:
        return json.load(answer)


rows, points = [], 0
with open(options.routes, encoding="utf-8") as routes:
    for line in routes:
        if len(rows) == options.traces:
            break
        path, body = line.rstrip("\n").split("\t")[:2]
        if path != "/route":
            continue
        request = json.loads(body)
        kept = {key: request[key] for key in ("costing", "costing_options") if key in request}
        segments = []
        try:
            legs = ask("route", {**kept, "locations": request["locations"]})["trip"]["legs"]
            if sum(leg["summary"]["length"] for leg in legs) * 1000 > options.metres:
                continue
            for leg in legs:
                walked = ask("trace_attributes", {**kept, "shape_match": "walk_or_snap", "encoded_polyline": leg["shape"]})
                shape = decode(walked["shape"])
                segments += [(shape[edge["begin_shape_index"] : edge["end_shape_index"] + 1], edge["speed"] / 3.6) for edge in walked["edges"]]
        except urllib.error.HTTPError:
            continue
        trace = trace_points(simulate(segments, rng))[:: options.every]
        if not 2 <= len(trace) <= options.points:
            continue
        rows.append(f"/{options.action}\t" + json.dumps({**kept, "shape_match": "map_snap", "shape": trace}, separators=(",", ":")))
        points += len(trace)
with open(options.out, "w", encoding="utf-8") as out:
    out.write("\n".join(rows) + "\n")
print(f"{len(rows)} traces with {points} points")
sys.exit(0 if rows else 1)
