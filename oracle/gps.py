"""Traces like those of a phone, from the streets of a route.

After simulate_gps of Valhalla 3.9.3 (src/midgard/util.cc, MIT)."""
import math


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
    """The places of each_second with an error that changes slowly, and its size."""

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


def trace_points(simulated):
    """The shape of a request, one point a second from eight in the morning."""
    return [
        {"lat": round(lat, 6), "lon": round(lon, 6), "accuracy": 5 * math.ceil((int(size) + 1) / 5), "time": 8 * 3600 + second}
        for second, ((lat, lon), size) in enumerate(simulated, 1)
    ]
