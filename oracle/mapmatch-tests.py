#!/usr/bin/env python3
"""Upstream's map matching tests, asked of a running server.

    mapmatch-tests.py http://127.0.0.1:8002 [--only NAME] [--routes 81] [--seed 527]

They are test/mapmatch.cc of Valhalla 3.9.3 (MIT), with its requests in
corpora/mapmatch-tests.utrecht.json. The server has to hold the graph of
`oracle/fetch.sh utrecht`, which is upstream's test file, and run with
upstream's test settings:

    {"meili": {"default": {"max_search_radius": 200, "search_radius": 15, "turn_penalty_factor": 200}}}

Upstream reads its answers from memory. Here they come over HTTP, so that the
same tests can be asked of Valhalla: legs and times are read from the OSRM
format, which lists every matching, and start times from the native one."""
import argparse
import json
import math
import pathlib
import random
import sys
import traceback
import urllib.error
import urllib.request

parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("server")
parser.add_argument("--only", help="run the tests whose names contain this")
parser.add_argument("--routes", type=int, default=81, help="how many random routes test_matcher follows")
parser.add_argument("--seed", type=int, default=527)
options = parser.parse_args()
CASES = json.loads((pathlib.Path(__file__).resolve().parent / "corpora" / "mapmatch-tests.utrecht.json").read_text())
NO_EDGE = 2**64 - 1
TESTS = []


class Refused(Exception):
    """An answer that says why there is none."""

    def __init__(self, status, body):
        super().__init__(f"{status} {json.dumps(body)[:200]}")
        self.code = body.get("error_code", body.get("code"))


def ask(action, request):
    query = urllib.request.Request(f"{options.server.rstrip('/')}/{action}", json.dumps(request).encode(), {"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(query, timeout=60) as answer:
            return json.load(answer)
    except urllib.error.HTTPError as failure:
        raise Refused(failure.code, json.loads(failure.read() or b"{}")) from None


def test(run):
    TESTS.append((run.__name__, run))
    return run


def same(found, expected, what=""):
    assert found == expected, f"{what}: {found} instead of {expected}"


def near(found, expected, within, what):
    assert abs(found - expected) <= within, f"{what}: {found} instead of {expected}"


def refused(action, request, code):
    try:
        ask(action, request)
    except Refused as failure:
        same(failure.code, code, "error")
        return
    raise AssertionError(f"an answer instead of error {code}")


def names(edges, unnamed=None):
    found = []
    for edge in edges:
        found += edge.get("names") or ([unnamed] if unnamed else [])
    return found


def matchings(request):
    """The legs of each matching."""
    return [matching["legs"] for matching in ask("trace_route", {**request, "format": "osrm"})["matchings"]]


def routed(request):
    kept = {key: value for key, value in request.items() if key not in ("shape", "shape_match")}
    if "shape" in request:
        kept["locations"] = request["shape"]
    return [route["legs"] for route in ask("route", {**kept, "format": "osrm"})["routes"]]


def compare(expected, found):
    same([len(legs) for legs in found], [len(legs) for legs in expected], "legs of each route")
    for wanted, legs in zip(expected, found):
        for one, other in zip(wanted, legs):
            near(other["duration"], one["duration"], 1, "seconds")
            near(other["distance"], one["distance"], 100, "metres")


def decode(text):
    points, at, last = [], 0, [0, 0]
    while at < len(text):
        for axis in (0, 1):
            value = shift = 0
            while True:
                part = ord(text[at]) - 63
                at += 1
                value |= (part & 31) << shift
                shift += 5
                if part < 32:
                    break
            last[axis] += ~(value >> 1) if value & 1 else value >> 1
        points.append((last[0] / 1e6, last[1] / 1e6))
    return points


def metres(a, b):
    east = math.radians(b[1] - a[1]) * math.cos(math.radians((a[0] + b[0]) / 2))
    return 6378137 * math.hypot(math.radians(b[0] - a[0]), east)


def each_second(segments):
    """Where somebody is every second who drives the segments at their speeds."""
    places, wait = [segments[0][0][0]], 1.0
    for points, speed in segments:
        for a, b in zip(points, points[1:]):
            takes = metres(a, b) / speed
            passed = 0.0
            while takes - passed >= wait:
                passed += wait
                wait = 1.0
                share = passed / takes
                places.append((a[0] + (b[0] - a[0]) * share, a[1] + (b[1] - a[1]) * share))
            wait -= takes - passed
    return places


def simulate(segments, rng, smoothing=50, accuracy=75):
    """The places with an error that changes slowly, and how large it is."""

    def error():
        east, north = rng.uniform(-1, 1), rng.uniform(-1, 1)
        scale = rng.random() * accuracy / (math.hypot(east, north) or 1)
        return east * scale, north * scale

    errors, found = [error() for _ in range(smoothing)], []
    for lat, lon in each_second(segments):
        errors = errors[1:] + [error()]
        east, north = (sum(one[axis] for one in errors) / smoothing for axis in (0, 1))
        place = lat + north / 110567, lon + east / (111319.49 * math.cos(math.radians(lat)))
        found.append((place, metres((lat, lon), place)))
    return found


def within(all_edges, part):
    return any(all_edges[at : at + len(part)] == part for at in range(len(all_edges) - len(part) + 1))


@test
def test_matcher():
    rng = random.Random(options.seed)
    tested = 0
    while tested < options.routes:
        start, end = ((52.0698 + 0.0334 * rng.random(), 5.0819 + 0.053 * rng.random()) for _ in range(2))
        if not 1000 <= metres(start, end) <= 2000:
            continue
        places = [{"lat": round(lat, 6), "lon": round(lon, 6)} for lat, lon in (start, end)]
        try:
            leg = ask("route", {"costing": "auto", "locations": places})["trip"]["legs"][0]
        except Refused:
            continue
        # Upstream does not hold a street that comes twice against the match.
        streets = [name for maneuver in leg["maneuvers"] for name in maneuver.get("street_names", [])]
        looped = len(set(streets)) != len(streets)
        walked = ask("trace_attributes", {"date_time": {"type": 1, "value": "2019-10-31T18:30"}, "costing": "auto", "shape_match": "edge_walk", "encoded_polyline": leg["shape"]})
        shape = decode(walked["shape"])
        edges = [edge["id"] for edge in walked["edges"]]
        assert edges, places
        segments = [(shape[edge["begin_shape_index"] : edge["end_shape_index"] + 1], edge["speed"] / 3.6) for edge in walked["edges"]]
        trace = [
            {"lat": round(place[0], 6), "lon": round(place[1], 6), "accuracy": 5 * math.ceil((int(size) + 1) / 5), "time": 8 * 3600 + second}
            for second, (place, size) in enumerate(simulate(segments, rng), 1)
        ]
        matched = ask("trace_attributes", {"costing": "auto", "shape_match": "map_snap", "shape": trace})
        if not within(edges, [edge["id"] for edge in matched["edges"]][1:-1]):
            if looped:
                continue
            raise AssertionError(f"the match of {places} did not follow its route")
        check_points(matched)
        tested += 1


def check_points(matched):
    found = []
    for point in matched["matched_points"]:
        edge = point.get("edge_index", NO_EDGE)
        assert point["type"] != "matched" or edge != NO_EDGE, "a matched point without an edge"
        assert point["type"] != "unmatched" or edge == NO_EDGE, "an unmatched point with an edge"
        found.append(edge)
    return found


@test
def test_distance_only():
    found = names(ask("trace_attributes", CASES["test_distance_only"][0])["edges"])
    assert "Jan Pieterszoon Coenstraat" in found, found


@test
def test_matched_points():
    matched = ask("trace_attributes", CASES["test_matched_points"][0])
    points = check_points(matched)
    same((points[0], points[-1]), (0, len(matched["edges"]) - 1), "edges of the ends")


@test
def test_trace_route_breaks():
    found = [len(ask("trace_route", request)["trip"]["legs"]) for request in CASES["test_trace_route_breaks"]]
    same(found, [2, 1, 1, 1, 1], "legs")


@test
def test_edges_discontinuity_with_multi_routes():
    expected = [(3, 3, True), (3, 3, True), (2, 3, True), (3, 3, False), (1, 9, True), (1, 1, True), (2, 7, True), (2, 2, False)]
    for at, (request, (routes, legs, timed)) in enumerate(zip(CASES["test_edges_discontinuity_with_multi_routes"], expected)):
        found = matchings(request)
        same((len(found), sum(map(len, found))), (routes, legs), f"case {at}: routes and legs")
        native = ask("trace_route", {key: value for key, value in request.items() if key != "format"})
        for trip in [native["trip"], *(other["trip"] for other in native.get("alternates", []))]:
            same("date_time" in trip["locations"][0], timed, f"case {at}: has a start time")


@test
def test_disconnected_edges_expect_no_route():
    refused("trace_route", CASES["test_disconnected_edges_expect_no_route"][0], 442)


@test
def test_matching_indices_and_waypoint_indices():
    expected = [
        [(0, 0), (0, None), (0, None), (0, 1), (1, 0), (1, None), (1, None), (1, None), (1, 1)],
        [(0, 0), (0, 1), (1, 0), (1, 1), (2, 0), (2, None), (2, 1)],
    ]
    for request, points in zip(CASES["test_matching_indices_and_waypoint_indices"], expected):
        found = [(point["matchings_index"], point["waypoint_index"]) for point in ask("trace_route", request)["tracepoints"] if point]
        same(found, points, "matching and waypoint of each point")


@test
def test_time_rejection():
    found = names(ask("trace_attributes", CASES["test_time_rejection"][0])["edges"])
    assert "Jan Pieterszoon Coenstraat" not in found, found


@test
def test32bit():
    ask("route", CASES["test32bit"][0])


@test
def test_trace_route_edge_walk_expected_error_code():
    refused("trace_route", CASES["test_trace_route_edge_walk_expected_error_code"][0], 443)


@test
def test_trace_route_map_snap_expected_error_code():
    refused("trace_route", CASES["test_trace_route_map_snap_expected_error_code"][0], 442)


@test
def test_trace_attributes_edge_walk_expected_error_code():
    refused("trace_attributes", CASES["test_trace_attributes_edge_walk_expected_error_code"][0], 443)


@test
def test_trace_attributes_map_snap_expected_error_code():
    refused("trace_attributes", CASES["test_trace_attributes_map_snap_expected_error_code"][0], 444)


@test
def test_topk_validate():
    first, second = CASES["test_topk_validate"]
    ask("trace_attributes", first)
    same(len(ask("trace_attributes", second).get("alternate_paths", [])), 0, "alternates")


def alternates(name, best, other, unnamed=None):
    matched = ask("trace_attributes", CASES[name][0])
    same(names(matched["edges"]), best, "best")
    same(matched["confidence_score"], 1, "confidence of the best")
    second = matched["alternate_paths"][0]
    same(names(second["edges"], unnamed), other, "alternate")
    assert second["confidence_score"] < 1, second["confidence_score"]
    assert matched["raw_score"] < second["raw_score"], (matched["raw_score"], second["raw_score"])


@test
def test_topk_fork_alternate():
    alternates("test_topk_fork_alternate", ["Louis Saalbornlaan", "Cor Ruyslaan"], ["Louis Saalbornlaan"] * 2)


@test
def test_topk_loop_alternate():
    around = ["Louis Bouwmeesterlaan"] * 2 + ["Eduard Verkadelaan"] * 4 + ["Louis Bouwmeesterlaan"]
    alternates("test_topk_loop_alternate", ["Louis Bouwmeesterlaan"] * 6, around)


@test
def test_topk_frontage_alternate():
    alternates("test_topk_frontage_alternate", ["Rubenslaan"] * 2, ["Rubenslaan"] * 3, "<empty>")


@test
def test_now_matches():
    request = CASES["test_now_matches"][0]
    shape = ask("trace_route", request)["trip"]["legs"][0]["shape"]
    walked = ask("trace_route", {"date_time": {"type": 0}, "shape_match": "edge_walk", "costing": "auto", "encoded_polyline": shape})
    assert walked["trip"]["legs"]


@test
def test_leg_duration_trimming():
    cases = iter(CASES["test_leg_duration_trimming"])
    for at, count in enumerate([2, 2, 2, 1, 1, 1, 1, 1, 1]):
        parts = [next(cases) for _ in range(count)]
        expected = [legs for part in parts for legs in routed({"costing": "auto", "locations": part})]
        found = matchings({"costing": "auto", "shape_match": "map_snap", "shape": sum(parts, [])})
        same([len(legs) for legs in found], [len(legs) for legs in expected], f"case {at}: legs of each route")
        for wanted, legs in zip(expected, found):
            for one, other in zip(wanted, legs):
                near(other["duration"], one["duration"], 0.1, f"case {at}: seconds")


@test
def test_discontinuity_on_same_edge():
    for at, (request, legs) in enumerate(zip(CASES["test_discontinuity_on_same_edge"], [[1, 1], [1, 1], [1, 1, 1], [2, 2]])):
        answer = ask("trace_route", request)
        found = [matching["legs"] for matching in answer["matchings"]]
        same([len(one) for one in found], legs, f"case {at}: legs of each route")
        points = {}
        for point in answer["tracepoints"]:
            if point and point["waypoint_index"] is not None:
                points[point["matchings_index"], point["waypoint_index"]] = point["location"]
        for matching, one in enumerate(found):
            for index, leg in enumerate(one):
                ends = [{"lat": lat, "lon": lon, "node_snap_tolerance": 0} for lon, lat in (points[matching, index], points[matching, index + 1])]
                near(leg["duration"], routed({"costing": "auto", "locations": ends})[0][0]["duration"], 0.1, f"case {at}, matching {matching}, leg {index}: seconds")


@test
def test_discontinuity_duration_trimming():
    for request, seconds in zip(CASES["test_discontinuity_duration_trimming"], [(26.459, 0.97, 0.454), (48.159, 0.64, 0.961), (93.388, 2.431, 1.899)]):
        found = matchings(request)
        same([len(legs) for legs in found], [1, 2], "legs of each route")
        for leg, expected in zip(sum(found, []), seconds):
            near(leg["duration"], expected, 0.1, "seconds")


@test
def test_transition_matching():
    for request, seconds in zip(CASES["test_transition_matching"], (3.4, 5.0)):
        found = matchings(request)
        same(len(found), 1, "routes")
        for leg in found[0]:
            near(leg["duration"], seconds, 0.1, "seconds")


@test
def test_loop_matching():
    for request in CASES["test_loop_matching"]:
        compare(routed(request), matchings(request))


@test
def test_loop_matching_walk_or_snap():
    for request in CASES["test_loop_matching_walk_or_snap"]:
        compare(matchings({**request, "shape_match": "map_snap"}), matchings(request))


@test
def test_intersection_matching():
    for request in CASES["test_intersection_matching"]:
        compare(routed(request), matchings(request))


@test
def test_degenerate_match():
    for legs in matchings(CASES["test_degenerate_match"][0]):
        for leg in legs:
            assert leg["duration"] >= 0, leg["duration"]


@test
def interpolation():
    for request in CASES["interpolation"]:
        same([len(legs) for legs in matchings(request)], [3], "legs of each route")


@test
def duplicated_end_points():
    for request in CASES["duplicated_end_points"]:
        same([len(legs) for legs in matchings(request)], [len(request["shape"]) - 1], "legs of each route")


@test
def no_edge_candidates():
    for request, code in zip(CASES["no_edge_candidates"], ("NoSegment", "NoSegment", "NoRoute")):
        refused("trace_route", request, code)


@test
def test_breakage_distance_error_handling():
    refused("trace_route", CASES["test_breakage_distance_error_handling"][0], 172)


REFERENCES = ["CwOduyULYiKJAAAV//0iGQ==", "CwOdxCULYCKKAAAN//8iGg==", "CwOdySULXyKLAAAf//EiGw==", "CwOd1yULWCKLAQBV/84iGw=="]


@test
def openlr_parameter_true_osrm_api():
    found = ask("trace_route", CASES["openlr_parameter_true_osrm_api"][0])["matchings"]
    same([matching["linear_references"] for matching in found], [REFERENCES], "references")


@test
def openlr_parameter_true_native_api():
    same(ask("trace_route", CASES["openlr_parameter_true_native_api"][0])["trip"]["linear_references"], REFERENCES, "references")


@test
def openlr_parameter_falsy_api():
    for request in CASES["openlr_parameter_falsy_api"]:
        found = ask("trace_route", request)["matchings"]
        same(["linear_references" in matching for matching in found], [False], "has references")


@test
def openlr_parameter_falsy_native_api():
    for request in CASES["openlr_parameter_falsy_native_api"]:
        assert "linear_references" not in ask("trace_route", request)["trip"]


chosen = [(name, run) for name, run in TESTS if not options.only or options.only in name]
failed = 0
for name, run in chosen:
    try:
        run()
        print(f"PASS {name}")
    except Exception as failure:  # each test speaks for itself
        failed += 1
        print(f"FAIL {name}: {failure if isinstance(failure, (AssertionError, Refused)) else traceback.format_exc()}")
print(f"{len(chosen) - failed} of {len(chosen)} tests pass")
sys.exit(1 if failed or not chosen else 0)
