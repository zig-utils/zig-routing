# Map matching against Valhalla

**Result.** All 34 of upstream's map matching tests pass. On its own graph zig-routing matches 2.2 to 2.9 times as many traces per second as Valhalla 3.9.3, so the goal of 5 times is missed. Memory stays flat over more than a million traces.

## Upstream's tests

`test/mapmatch.cc` runs against a server with the graph it was written for, upstream's Utrecht extract, and with its settings. `oracle/mapmatch-tests.py` asks the same of any server:

```sh
python3 oracle/mapmatch-tests.py http://127.0.0.1:8003 --reference http://127.0.0.1:8002
```

| Server | Pass | Of these only because Valhalla answers the same |
|---|---:|---:|
| Valhalla 3.9.3 | 31 of 34 | |
| zig-routing with Valhalla's graph | 34 of 34 | 3 |
| zig-routing with its own graph | 34 of 34 | 2 |

Upstream builds its test map with predicted speeds and construction sites, which this graph does not have. `test_discontinuity_duration_trimming` and `test_loop_matching` expect times of that map. Valhalla fails them here as well and answers the same seconds as we do. In `test_matcher`, one of the 81 random traces matches another way than its route, with both engines on Valhalla's graph. On our own graph it does not.

One answer differs on purpose. If the first street of an `edge_walk` has several points within about 2 m of its end, Valhalla tries only the first of them and refuses some walks along its own routes. We try each.

## Speed

Traces follow the routes of the Utrecht corpus, with a point each second or each five seconds of the drive and up to 75 m beside the street, as upstream's tests make them (`oracle/gps.py`). The 400 traces have 388,922 points, or 151,744 with one each five seconds.

Requests per second, with the median response time in milliseconds. Each value is the median of three rounds of eight seconds.

| Request | Points every | Connections | Valhalla | Ours, Valhalla's graph | Ours, own graph | Own graph against Valhalla |
|---|---:|---:|---:|---:|---:|---:|
| `/trace_route` | 1 s | 1 | 83 (12.4) | 44 (23.5) | 188 (5.3) | 2.3x |
| `/trace_route` | 1 s | 4 | 277 (14.4) | 176 (23.3) | 713 (5.5) | 2.6x |
| `/trace_route` | 5 s | 1 | 135 (6.3) | 64 (15.5) | 332 (2.7) | 2.5x |
| `/trace_route` | 5 s | 4 | 454 (7.7) | 248 (16.2) | 1,309 (2.7) | 2.9x |
| `/trace_attributes` | 1 s | 1 | 80 (12.7) | 44 (23.8) | 180 (5.6) | 2.2x |
| `/trace_attributes` | 1 s | 4 | 280 (14.2) | 174 (23.5) | 679 (5.8) | 2.4x |
| `/trace_attributes` | 5 s | 1 | 133 (6.3) | 63 (15.6) | 315 (2.9) | 2.4x |
| `/trace_attributes` | 5 s | 4 | 456 (7.7) | 246 (16.3) | 1,249 (2.9) | 2.7x |

At one connection and a point each second, that is about 183,000 points per second. A graph that is converted from Valhalla's tiles makes matching slower than Valhalla is. It is there to compare answers, not to serve.

A GitHub runner with 4 cores, Neoverse-N2. Client and server share the machine. [Run](https://github.com/zig-utils/zig-routing/actions/runs/53074793072)

## Memory

1.1 million traces in a row, 100,000 at a time with four connections: the process held 88,928 kB after the first batch and 88,932 kB after the last, with 23 open files each time and without an error.

A request keeps at most 8 MiB of street shapes around its trace (`shape_cache_bytes` in `src/match/candidates.zig`). Once warm, neither endpoint asks for more memory, which `traces need no more memory once the server is warm` in `test/gurka/assemble.zig` checks.
