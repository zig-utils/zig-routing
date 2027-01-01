#!/usr/bin/env python3
"""Let `zr traffic poll` ask a feed for hours in which much goes wrong, and see
whether the routes of a server follow what the feed says.

    feed-soak.py BUNDLE [oracle/corpora/openlr.utrecht.txt] --hours 4 --out soak.json

The feed is a server in this script. It has a new document every three minutes
and answers late, not at all, with errors, with half a document or with the page
of a proxy at times, and once it is gone for 40 minutes. After a quarter of the
time a refresh replaces the graph. The run fails if the poller or the server
ends, if a speed that is fresh enough is not in a route, or if the poller asks
more often than it was told to.

The speed of a route is that of its sections by `/trace_attributes`, which have
no time at junctions in them."""
import argparse
import base64
import collections
import http.server
import json
import os
import pathlib
import random
import shutil
import signal
import subprocess
import sys
import threading
import time
import urllib.request

here = pathlib.Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("bundle")
parser.add_argument("corpus", nargs="?", default=here / "corpora" / "openlr.utrecht.txt", type=pathlib.Path)
parser.add_argument("--zr", default="zr")
parser.add_argument("--hours", type=float, default=4)
parser.add_argument("--seed", type=int, default=1)
parser.add_argument("--port", type=int, default=8790)
parser.add_argument("--out", default="feed-soak.json")
options = parser.parse_args()

every_s, new_s, max_age_s = 30, 180, 900
rng = random.Random(options.seed)
# Of the lines long enough to check, those that share no way with another one of
# them. No other line of the feed runs over those ways either, or one street
# would have two speeds.
lines = {}
for line in options.corpus.read_text().splitlines():
    if line and not line.startswith("#"):
        code, ways = line.split()
        parts = [part.split(":") for part in ways.split(",")]
        lines[code] = (sum(int(metres) for _, metres in parts), {way for way, _ in parts})
checked, taken = [], set()
for code, (metres, ways) in sorted(lines.items(), key=lambda one: -one[1][0]):
    if 300 < metres < 1500 and not ways & taken:
        checked.append((code, metres))
        taken |= ways
streets = checked + [(code, metres) for code, (metres, ways) in lines.items() if not ways & taken]


def ends(code):
    """The first and the last point of a line location."""
    raw = base64.b64decode(code)
    whole = [int.from_bytes(raw[at:at + 3], "big", signed=True) for at in (1, 4)]
    lng, lat = ((value - (0.5 if value > 0 else -0.5 if value < 0 else 0)) * 360 / 2**24 for value in whole)
    first = (lng, lat)
    at = 10
    while at + 6 <= len(raw):
        lng += int.from_bytes(raw[at:at + 2], "big", signed=True) / 1e5
        lat += int.from_bytes(raw[at + 2:at + 4], "big", signed=True) / 1e5
        at += 7
    return first, (lng, lat)


class Feed:
    """What the feed has now, and what it did."""

    def __init__(self):
        self.lock = threading.Lock()
        self.done = collections.Counter()
        self.version = None
        self.body = b""
        self.speeds = {}
        # The last document that was sent whole, with its time.
        self.sent = None
        self.last = None
        self.least_s = 1e9
        self.gone = (0, 0)
        # What was sent before this may be for a graph that is replaced.
        self.counts_from = 0

    def document(self, now):
        version = int(now) // new_s
        if version != self.version:
            self.version = version
            self.speeds = {code: rng.randint(20, 45) for code, _ in streets}
            rows = [{"where": code, "kmh": speed, "at": version * new_s} for code, speed in self.speeds.items()]
            rows += [{"where": "nonsense", "kmh": 10, "at": version * new_s}, {"kmh": 10}]
            self.body = json.dumps({"parts": rows}).encode()
        return f'"{version}"'


feed = Feed()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def answer(self, status, body, headers=(), length=None):
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body) if length is None else length))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        with feed.lock:
            now = time.time()
            if feed.last is not None:
                feed.least_s = min(feed.least_s, now - feed.last)
            feed.last = now
            tag = feed.document(now)
            body, version, speeds = feed.body, feed.version, feed.speeds
            what = "gone" if feed.gone[0] <= now < feed.gone[1] else rng.choices(
                ["well", "late", "error", "busy", "half", "proxy", "nothing", "reset"], [88, 1, 3, 2, 2, 2, 1, 1])[0]
            if what == "well" and self.headers.get("If-None-Match") == tag:
                what = "unchanged"
            feed.done[what] += 1
        try:
            if what in ("gone", "reset"):
                self.connection.close()
            elif what == "late":
                time.sleep(45)
                self.connection.close()
            elif what == "error":
                self.answer(503, b"Service Unavailable")
            elif what == "busy":
                self.answer(429, b"", [("Retry-After", "90")])
            elif what == "half":
                self.answer(200, body[:len(body) // 2], length=len(body))
            elif what == "proxy":
                self.answer(200, b"<html><body>Bad Gateway</body></html>")
            elif what == "nothing":
                self.answer(200, b"")
            elif what == "unchanged":
                self.answer(304, b"", [("ETag", tag)])
            else:
                self.answer(200, body, [("ETag", tag)])
                with feed.lock:
                    if now >= feed.counts_from:
                        feed.sent = (version * new_s, speeds, time.time())
        except OSError:
            feed.done["broken pipe"] += 1


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, *_):
        pass


def memory_kb(pid):
    try:
        for line in open(f"/proc/{pid}/status"):
            if line.startswith("VmRSS"):
                return int(line.split()[1])
    except OSError:
        pass
    return 0


def ask(path, **body):
    body |= {"costing": "auto", "date_time": {"type": 0}}
    request = urllib.request.Request(f"http://127.0.0.1:{options.port + 1}/{path}", json.dumps(body).encode(), {"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=20) as answer:
        return json.load(answer)


def route(start, end):
    """Its length, and its shape."""
    trip = ask("route", locations=[{"lon": start[0], "lat": start[1]}, {"lon": end[0], "lat": end[1]}], directions_type="none")["trip"]
    return trip["summary"]["length"] * 1000, trip["legs"][0]["shape"]


def speed(shape):
    """The mean speed along a route, without its junctions."""
    edges = ask("trace_attributes", encoded_polyline=shape, shape_match="edge_walk",
                filters={"action": "include", "attributes": ["edge.length", "edge.speed"]})["edges"]
    return sum(edge["length"] for edge in edges) / sum(edge["length"] / edge["speed"] for edge in edges)


mock = Server(("127.0.0.1", options.port), Handler)
threading.Thread(target=mock.serve_forever, daemon=True).start()
work = pathlib.Path(options.out).resolve().parent
# A refresh points the link to a new directory.
served = work / "current"


def serve(name):
    shutil.copytree(options.bundle, work / name)
    for left in ("traffic-live.bin", "traffic-expiry.bin"):
        (work / name / left).unlink(missing_ok=True)
    (work / "next").symlink_to(name)
    os.replace(work / "next", served)


serve("graph-1")
(work / "feeds.json").write_text(json.dumps({"feeds": [{
    "name": "mock", "url": f"http://127.0.0.1:{options.port}/", "attribution": "Nobody", "licence": "CC0-1.0", "every_s": every_s,
    "layout": {"format": "json", "rows": "parts", "openlr": "where", "speed": "kmh", "observed_at": "at", "clock": "unix"}}]}))
(work / "server.json").write_text(json.dumps({
    "zig_routing": {"bundle_path": str(served)}, "httpd": {"service": {"listen": f"tcp://127.0.0.1:{options.port + 1}"}}}))
reports = work / "feed-reports.jsonl"
programs = {
    "server": subprocess.Popen([options.zr, "--config", str(work / "server.json"), "serve"], stdout=open(work / "server.log", "w"), stderr=subprocess.STDOUT, start_new_session=True),
    "poller": subprocess.Popen([options.zr, "traffic", "poll", str(served), str(work / "feeds.json"), "--max-age", str(max_age_s)],
                               stdout=open(reports, "w"), stderr=open(work / "poller.log", "w"), start_new_session=True),
}
faults, checks, memory = [], collections.Counter(), []
measured = collections.defaultdict(list)
begin = time.time()
until = begin + options.hours * 3600
refresh_at = begin + (until - begin) / 4
feed.gone = (begin + (until - begin) / 2, begin + (until - begin) / 2 + min(2400, (until - begin) / 6))
try:
    time.sleep(20)
    # Long streets that a car follows from one end to the other.
    probes, refused = [], collections.Counter()
    for code, metres in checked:
        if len(probes) == 12:
            break
        start, end = ends(code)
        try:
            length, _ = route(start, end)
        except OSError as error:
            refused[str(error)] += 1
            continue
        if abs(length - metres) < 15:
            probes.append((code, metres, start, end))
    if not probes:
        faults.append(f"no street to check, refused: {dict(refused)}")
    while time.time() < until and not faults:
        time.sleep(30)
        for name, program in programs.items():
            if program.poll() is not None:
                faults.append(f"the {name} ended with {program.returncode}")
        memory.append([round(time.time() - begin)] + [memory_kb(program.pid) for program in programs.values()])
        if refresh_at and time.time() >= refresh_at:
            refresh_at = None
            serve("graph-2")
            programs["server"].send_signal(signal.SIGHUP)
            with feed.lock:
                feed.sent, feed.counts_from = None, time.time() + 10
            checks["refresh"] += 1
        with feed.lock:
            sent = feed.sent
        # A document needs a moment to arrive, and is forgotten at some point.
        if sent is None or not (sent[2] + 10 < time.time() < sent[0] + max_age_s - 60):
            checks["nothing fresh"] += 1
            continue
        code, metres, start, end = rng.choice(probes)
        try:
            length, shape = route(start, end)
            driven = speed(shape) if abs(length - metres) <= 15 else None
        except OSError as error:
            faults.append(f"a route failed: {error}")
            continue
        with feed.lock:
            if feed.sent is not sent:
                continue
        if driven is None:
            checks["another way"] += 1
            continue
        measured[code].append((round(time.time() - begin), sent[1][code], driven))
finally:
    ended = {}
    for name, program in programs.items():
        if program.poll() is None:
            program.send_signal(signal.SIGTERM)
        try:
            ended[name] = program.wait(60)
        except subprocess.TimeoutExpired:
            ended[name] = "did not stop"
        try:
            os.killpg(program.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass

for code, rows in measured.items():
    # Speeds are kept in steps of 2 km/h and told in whole ones, and a few
    # metres at the ends are not in the feed.
    wrong = [row for row in rows if abs(row[2] - row[1]) > 1.5 + 0.05 * row[1]]
    checks["wrong"] += len(wrong)
    checks["right"] += len(rows) - len(wrong)
    print(f"{code}: {len(rows)} routes, off by {min(went - said for _, said, went in rows):.1f} to {max(went - said for _, said, went in rows):.1f} km/h", flush=True)
    for second, said, went in wrong:
        print(f"{code}: after {second} s the feed said {said} km/h, and the route had {went:.1f}", flush=True)
results = collections.Counter(json.loads(line)["result"] for line in reports.read_text().splitlines() if line.startswith("{"))
if checks["right"] < 10 or checks["wrong"]:
    faults.append("routes did not follow the feed")
if feed.least_s < every_s - 1:
    faults.append(f"asked again after {feed.least_s:.1f} s")
if any(code != 0 for code in ended.values()):
    faults.append(f"ended with {ended}")
report = {
    "hours": round((time.time() - begin) / 3600, 2), "seed": options.seed, "streets": len(streets), "feed": dict(feed.done), "reports": dict(results),
    "routes": dict(checks), "least_s_between_requests": round(feed.least_s, 1), "faults": faults,
    "memory_kb": {"columns": ["second", *programs], "rows": memory[:: max(1, len(memory) // 24)] + memory[-1:]},
}
pathlib.Path(options.out).write_text(json.dumps(report, indent=1) + "\n")
print(json.dumps({key: value for key, value in report.items() if key != "memory_kb"}))
sys.exit(1 if faults else 0)
