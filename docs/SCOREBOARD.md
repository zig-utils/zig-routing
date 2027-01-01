# Valhalla 3.9.3 baseline scoreboard

Valhalla ran on native x86-64 Linux on a c7a.2xlarge with eight AMD EPYC 9R14
cores, 16 GiB of RAM and 16 GiB of swap. The 250 GiB gp3 volume was provisioned
for 5,000 IOPS and 500 MiB/s. Six Valhalla workers served requests using the
production pruning settings. The ReleaseFast `zr bench` client, built from
`ccbde15`, used one thread on the same host. The raw reports record the image digest,
kernel, corpus SHA-256 and dataset input checksums. [Raw reports](../bench/baseline)

## Production comparison

| US+DACH workload | Valhalla 3.9.3 | zig-routing target |
| --- | --- | --- |
| Pedestrian and bicycle routes, 1 to 80 km | p50/p99 14.516/618.660 ms at one connection and 42.205/782.238 ms at eight | Phase 3 cutover requires p50 and p99 at or below Valhalla's. Scoreboard target is at least 5x lower. |
| Auto routes, 200 / 1,000 / 4,000 km | p50 45.875 / 83.886 / 346.030 ms at one connection and 58.458 / 119.013 / 433.062 ms at eight. Median settled pairs 101,499.5 / 176,270 / 598,618. | At least 20x fewer edges settled and 10x lower p50 |
| Bulk elevation | 5,956 points/s at one connection and 33,935 points/s at eight | At least 10x points/s |
| Startup to first HTTP response | 0.369 s through the first successful `/status` | Under 1 s, first-request p99 within 2x warm |
| Memory after soak | 89.117 GiB process RSS, 14.151 GiB charged to the container shortly before the final sample | Flat memory use, under 256 MB scratch per thread |
| Regional graph build and peak scratch | 2 h 40 min 20 s, 76.875 GiB of intermediate tile files, 98.620 GiB of peak added filesystem usage | Planet build under 1 h on 32 vCPUs, scratch under 100 GiB |

The targets come from the plan. Dedicated time-dependent, matrix, isochrone,
map-matching and planet baselines are tracked by their phases. Every corpus
in the pinned regional set appears below. [Targets](PLAN.md#scoreboard-what-beat-their-perf-means) ·
[Worldwide replay](https://github.com/zig-utils/zig-routing/issues/264)

## Regional replays

Each cell averages the corresponding metric from the two accepted replays.
All measured requests count toward throughput, including upstream HTTP error
responses. The raw reports give the HTTP status counts. All accepted replays
completed with zero transport errors, timeouts or unsent requests. The
largest p50 difference across the 32 pairs was 4.966%, relative to the smaller
p50.

| Corpus | Corpus requests | 1 conn p50 ms | p99 ms | req/s | 8 conns p50 ms | p99 ms | req/s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `de-benchmark.us-dach` | 2550 | 38.535 | 106.430 | 24.1 | 56.099 | 164.626 | 126.8 |
| `height.liechtenstein` | 300 | 0.240 | 1.987 | 2,141.4 | 0.774 | 2.515 | 9,178.3 |
| `height.us-dach` | 1000 | 46.006 | 174.064 | 22.1 | 61.997 | 190.317 | 125.8 |
| `height.utrecht` | 300 | 0.270 | 1.745 | 2,072.5 | 0.864 | 2.376 | 8,924.2 |
| `route-auto-1000km.us-dach` | 500 | 83.886 | 255.853 | 10.6 | 119.013 | 351.273 | 56.9 |
| `route-auto-10km.liechtenstein` | 300 | 3.080 | 6.603 | 309.7 | 4.489 | 9.110 | 1,698.1 |
| `route-auto-10km.us-dach` | 500 | 11.862 | 45.875 | 73.0 | 15.892 | 58.720 | 406.9 |
| `route-auto-10km.utrecht` | 300 | 7.832 | 18.350 | 115.0 | 10.093 | 23.593 | 721.2 |
| `route-auto-200km.us-dach` | 500 | 45.875 | 170.918 | 18.6 | 58.458 | 252.183 | 95.3 |
| `route-auto-4000km.us-dach` | 500 | 346.030 | 591.921 | 2.9 | 433.062 | 910.164 | 15.8 |
| `route-foot-bike.liechtenstein` | 1000 | 2.036 | 8.192 | 401.8 | 3.367 | 9.470 | 2,161.5 |
| `route-foot-bike.us-dach` | 5000 | 14.516 | 618.660 | 15.1 | 42.205 | 782.238 | 80.7 |
| `route-foot-bike.utrecht` | 1000 | 5.472 | 19.792 | 154.2 | 7.373 | 23.396 | 938.3 |
| `upstream.liechtenstein` | 240 | 3.531 | 6.128 | 279.6 | 4.915 | 9.994 | 1,552.2 |
| `upstream.us-dach` | 19800 | 46.531 | 377.487 | 14.0 | 60.686 | 461.373 | 85.2 |
| `upstream.utrecht` | 13 | 1.565 | 11.731 | 403.3 | 2.818 | 15.073 | 2,155.1 |

The point counts sum the input shape lengths for each complete corpus cycle.
Encoded polylines contribute one point per latitude/longitude pair. The
corpora omit resampling. All three regional baselines use the pinned gzip
elevation inputs. The separate raw HGT comparison changes the input encoding
for both servers. [Raw HGT comparison](../oracle/README.md#usdach-height-throughput)

| Dataset | Points per corpus cycle | Points/s at 1 connection | Points/s at 8 connections |
| --- | ---: | ---: | ---: |
| Liechtenstein | 72,310 | 516,154 | 2,212,281 |
| US+DACH | 269,702 | 5,956 | 33,935 |
| Utrecht | 75,189 | 519,426 | 2,236,665 |

### zig-routing against Valhalla on the height corpora

The table above is from the benchmark host. This comparison ran on GitHub's
machines with four cores, where the client shares them with the server. Both
servers use four threads and take turns, and each number is the median of three
rounds. The corpus is `height.us-dach` with the 188 pinned tiles that it needs.
Valhalla reads raw HGT files. zig-routing reads the same files, or the pack
that is made from them.

| CPU | Connections | Valhalla, requests/s | zig-routing, raw HGT | zig-routing, packed | p99 in ms: Valhalla / raw / packed |
| --- | ---: | ---: | ---: | ---: | ---: |
| Xeon 6975P-C | 1 | 2,026 | 21,794 (10.8x) | 13,220 (6.5x) | 1.872 / 0.136 / 0.246 |
| Xeon 6975P-C | 4 | 4,452 | 94,951 (21.3x) | 47,952 (10.8x) | 2.990 / 0.141 / 0.306 |
| Xeon 6975P-C | 8 | 4,999 | 90,931 (18.2x) | 46,507 (9.3x) | 4.170 / 0.236 / 0.503 |
| Neoverse-N2 | 1 | 1,349 | 13,836 (10.3x) | 9,729 (7.2x) | 2.695 / 0.173 / 0.265 |
| Neoverse-N2 | 4 | 3,245 | 54,535 (16.8x) | 38,092 (11.7x) | 3.580 / 0.178 / 0.278 |
| Neoverse-N2 | 8 | 4,102 | 55,421 (13.5x) | 38,264 (9.3x) | 4.833 / 0.335 / 0.517 |

On the same files zig-routing answers at least ten times as many requests in
every row. The pack takes 861 MB in place of 4.9 GB, and unpacking it costs
the target at one and at eight connections. `zr diff` finds all 1,000 answers
of both readers equal to Valhalla's.

An hour of the corpus against the packed reader followed, with four
connections: 172 million requests on the Xeon and 133 million on the Neoverse,
none of which failed. The resident memory was 504,708 KiB before and after on
the first, and went from 503,104 to 503,112 KiB on the second.

The corpora of Liechtenstein and Utrecht are 10.5 to 17.3 times as fast on the
Neoverse. [All rounds](../bench/experiments/height.json)

## Matrices

A search per pair misses the pass line of experiment E6: 50x50 car matrices
in German cities take 1.2 s at the median on two cores, and 200x200 in a
region 24 s. [Numbers and breakdown](experiments/matrix-v1.md)

Tables between cells take their place where a request allows it. On Denmark a
1000x1000 car matrix takes 0.29 s on four cores, against a target of 5 s, and
every compared cell is the same. [Design and numbers](design/matrix-cells.md)

Gate E passes: against Valhalla 3.9.3 no cell out of 269,600 is unexplained on
the same streets, and 0.08% are on our own graph. A 50x50 car matrix of Utrecht
takes 18 ms at the median on four cores, and Valhalla's 1,262 ms.
[Comparison](experiments/matrix-parity.md)

## Isochrones

Gate F passes. 400 areas around random places in Utrecht and Liechtenstein, by
car within 5 to 30 minutes, by bicycle within 10 to 30 and on foot within 10
to 40, were compared by how much of them overlaps, which has to be 97%.

| Graph | Areas that pass | Least overlap |
| --- | ---: | ---: |
| Valhalla's own | 400 of 400 | 99.0% |
| Ours, from the same OSM file | 399 of 400 | 91.7% |

The one that fails is around a place that is a kilometre away from any street,
so that 20 minutes by car reach only a tiny area.

**The target of 5x is missed.** Median times on four cores, with one request
at a time:

| Utrecht | Valhalla | Our graph | Valhalla's graph, without tables |
| --- | ---: | ---: | ---: |
| Car, 30 minutes | 21 to 22 ms | 14.0 ms | 23.4 ms |
| Bicycle, 30 minutes | 24 ms | 14.8 ms | 24.1 ms |
| On foot, 40 minutes | 5.0 ms | 3.8 ms | 4.6 ms |

Our graph has the tables of the matrices, which let all cores take part. That
is 1.4 to 1.7 times as fast as Valhalla in Utrecht, and 1.1 to 1.4 times in
Liechtenstein. [Run](https://github.com/zig-utils/zig-routing/actions/runs/52677742551) ·
[Experiments](experiments/isochrone.md) ·
[#251](https://github.com/zig-utils/zig-routing/issues/251)

## Instructions

Gate D passes. 96.8% of the routes in Liechtenstein and 98.3% in Utrecht are
the same as Valhalla's in way, maneuvers, street names, instructions and GPX
file, against a target of 95%. The others are another way at the same cost.
[Comparison](experiments/guidance-parity.md)

## Traces

Gate G passes. All 1,144 traces of the two regions are matched to the same
streets in the same order, and `/trace_route` draws the same line for them.
[Comparison](experiments/guidance-parity.md#traces)

All 34 map matching tests of upstream pass. A server matches 2.2 to 2.9 times as
many traces per second as Valhalla on the same four cores. The goal of 5 times
is missed. Its memory is the same after 1.1 million traces as after 100,000.
[Measurement](../bench/experiments/map-matching.md)

## Startup, resident memory and build

| Dataset | Startup through first `/status` | Process RSS after soak |
| --- | ---: | ---: |
| Liechtenstein | 1.172 s | 0.639 GiB |
| Utrecht | 0.241 s | 0.697 GiB |
| US+DACH | 0.369 s | 89.117 GiB |

Startup includes the container launch and polls `/status` every 0.5 seconds
using the existing filesystem cache. The memory column uses `VmRSS` from
`/proc/1/status` inside the container. The large US+DACH process RSS includes
repeated mappings of tile pages. A sample 4.623 seconds before the final RSS
reported 87.564 GiB of file RSS and 14.151 GiB of cgroup memory charges,
including 11.781 GiB for mapped file pages. The cgroup also recorded 7.804 GiB
of swap. [Memory sample](../bench/baseline/memory-near-end.json) ·
[Linux process accounting](https://docs.kernel.org/filesystems/proc.html) ·
[Linux cgroup memory accounting](https://docs.kernel.org/admin-guide/cgroup-v2.html#memory)

US+DACH used the checksum-verified January 1, 2026 US and DACH extracts and
1,493 elevation tiles. The build took 9,620 seconds after input verification.
It produced an archive of 18,630 routing tiles occupying 24.974 GiB. The
five-second disk samples peaked at 76.875 GiB of intermediate tile files and
186.542 GiB of filesystem usage, an increase of 98.620 GiB over the pre-build
sample. [Build report](../bench/baseline/build.json)

## Settled edges

| Auto corpus | Requests | Routes traced | Median settled pairs | Min to max |
| --- | ---: | ---: | ---: | ---: |
| 200 km | 500 | 484 | 101,499.5 | 27,037 to 563,721 |
| 1,000 km | 500 | 493 | 176,270 | 49,880 to 674,265 |
| 4,000 km | 500 | 497 | 598,618 | 339,534 to 1,097,161 |

The trace covers all 1,474 successful routes in the three cohorts. The
remaining 26 requests returned HTTP 400 from Valhalla's route endpoint.
[Per-request report](../bench/baseline/us-dach/expansion.json)

Counts come from Valhalla's `/expansion` action on the same requests as the
timed auto replays. Each successful `/route` was replayed with
`action: "route"`, `dedupe: false` and `skip_opposites: false`. The median
uses distinct pairs of directed edge ID and search direction with status
`settled`. This counts forward and reverse settlements separately. The
raw report also gives the number of settlement events before deduplication.
The pinned protobuf and JSON traces agreed for the first three successful
routes in each distance cohort. Expansion ran separately from the timed
replays, with the oracle's default two workers. [Expansion API](https://github.com/valhalla/valhalla/blob/3.9.3/docs/docs/api/expansion.md)

## Small requests

How many requests per second the servers answer when there is next to nothing to work out: `/status`
by GET and by POST. Medians of three rounds on each of two machines with 4 cores, which the client
shares with the server. Both servers have 4 workers.

| Request | Connections | Valhalla req/s | zig-routing req/s | Ratio | Valhalla p99 ms | zig-routing p99 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GET | 1 | 2,848 | 29,555 | 10.4 | 0.442 | 0.041 |
| GET | 4 | 7,376 | 104,048 | 14.1 | 0.790 | 0.049 |
| GET | 16 | 12,510 | 132,872 | 10.6 | 1.982 | 0.332 |
| GET | 64 | 14,078 | 198,324 | 14.1 | 6.750 | 2.146 |
| POST | 1 | 2,886 | 29,336 | 10.2 | 0.416 | 0.041 |
| POST | 4 | 7,280 | 102,122 | 14.0 | 0.802 | 0.050 |
| POST | 16 | 12,616 | 129,398 | 10.3 | 1.966 | 0.344 |
| POST | 64 | 13,840 | 192,636 | 13.9 | 7.307 | 2.122 |

[Every round](../bench/experiments/echo.json)

## Congested long routes

zig-routing only, by car through Germany with live speeds: 30% of the drivable edges, picked at
random, at half their speed. p95 is 279 ms over 10 km, 1,751 ms over 100 km and more than 5 s over
350 km. Without traffic it is 2.5, 11.6 and 36.7 ms. The limit is 250 ms, which
[P10.06](https://github.com/zig-utils/zig-routing/issues/201) has to reach. There is no Valhalla
baseline for it. [E7](../bench/experiments/E7.md)

## Valhalla's own test maps

Valhalla 3.9.3 tests itself on small maps. 478 of them were built with both
engines, which then answered the requests of the tests and routed between the
places on the map. 48,308 of 51,688 answers are equal, and 2,602 are other
streets at the same cost. The list of
all suites says what the other 778 are.
[All 136 suites](upstream/gurka-tests.md)

## Search

The right place on top / in the first three, for the queries in
[bench/geocode](../bench/geocode/README.md). All three had the same OSM files
and ran on the same machine, one of GitHub's for each region
([run](https://github.com/zig-utils/zig-routing/actions/runs/53043552008)).

| Region | Queries | zig-routing | Photon | Nominatim |
| --- | ---: | ---: | ---: | ---: |
| Liechtenstein | 719 | 96.5% / 98.7% | 91.4% / 95.8% | 65.4% / 66.2% |
| Luxembourg | 1,243 | 92.1% / 97.2% | 87.0% / 91.6% | 70.5% / 72.2% |
| Bremen | 1,232 | 97.9% / 99.1% | 92.4% / 95.5% | 74.1% / 74.9% |
| Utrecht | 1,150 | 98.1% / 99.1% | 86.9% / 89.0% | 62.6% / 63.3% |
| Washington | 1,237 | 94.4% / 96.9% | 87.3% / 91.8% | 64.9% / 67.5% |

Most of the lead is in names with a typing error and in postcodes, which Photon
and Nominatim answer less often. With whole addresses all three are right at
least 99% of the time. Photon is ahead on names of places (100.0% against
99.7% in the first three) and on unfinished names (98.7% against 98.2%). The
ranking was changed while looking at these regions, so they favour ours.

Asked over HTTP one after another, half of the answers of our Nominatim
endpoint take at most 0.06 to 0.16 ms. Photon takes 6.8 to 9.4 ms and Nominatim
6.2 to 10.3 ms.

## Reproduction

Use the pinned Zig toolchain and native Linux oracle image on a host with
the same CPU count, memory and storage configuration. Run the build and
timed replays with the host otherwise idle. Save each run in a new directory.

```sh
bun tools/corpus/generate.ts
zig build -Doptimize=ReleaseFast
oracle/build.sh liechtenstein
oracle/build.sh utrecht
oracle/fetch.sh us-dach
python3 oracle/baseline-build.py us-dach bench/results/baseline/build.json
oracle/baseline.sh liechtenstein bench/results/baseline/liechtenstein
oracle/baseline.sh utrecht bench/results/baseline/utrecht
oracle/baseline.sh us-dach bench/results/baseline/us-dach
```

The runner verifies the pinned build key and corpus checksums. It uses
closed-loop replay and a two-second warm-up at each connection count.
US+DACH normally runs one complete corpus cycle. The two smaller datasets
repeat whole cycles to reach at least 5,000 requests per replay. Each
measurement retains up to four replays and accepts the first consecutive
pair within 5% on p50. An `-accepted.json` file gives the pair when an earlier
replay missed the timing limit.

The main US+DACH run exhausted its attempts at one connection for elevation
and 10 km auto. Both complete original series are in the raw reports.
To reproduce the accepted pairs, give each workload a fresh oracle and
a longer warm-up covering its prior observed corpus cycle. Measure five
complete cycles after the warm-up.

```sh
oracle/baseline.sh us-dach bench/results/baseline/height-c1 \
  --corpus height.us-dach.tsv --connections 1 --minimum-requests 5000 --warmup 78s
oracle/baseline.sh us-dach bench/results/baseline/auto-10km-c1 \
  --corpus route-auto-10km.us-dach.tsv --connections 1 --minimum-requests 2500 --warmup 30s
```

The reruns used the same image, dataset and configuration hashes as the
main series. The accepted JSON files are under
[`us-dach/recovery`](../bench/baseline/us-dach/recovery).
[Benchmark runner details](../oracle/README.md#valhalla-baseline-on-the-benchmark-host)

For settled edges, serve the built US+DACH dataset and use the oracle's HTTP
address as `ORACLE_URL`. Repeat for the requests in the 200, 1,000 and 4,000 km
corpora. Record the HTTP status when a route fails. For each successful
route, count distinct settled pairs from the JSON trace. The first 200 km
request can be checked with the following commands.

```sh
request=$(head -n 1 bench/corpora/route-auto-200km.us-dach.tsv | cut -f2-)
curl --fail --silent --show-error --json "$request" "$ORACLE_URL/route" >/dev/null &&
  jq -c '. + {action:"route", format:"json", dedupe:false, skip_opposites:false,
    expansion_properties:["edge_status","edge_id","expansion_type"]}' <<< "$request" |
  curl --fail --silent --show-error --json @- "$ORACLE_URL/expansion" |
  jq '[.features[].properties | select(.edge_status == "s") |
    [.edge_id, .expansion_type]] | unique | length'
```
