# zig-routing

A faithful port of the [Valhalla](https://github.com/valhalla/valhalla) routing engine to Zig, built
to be much faster, with no dependencies beyond the Zig standard library and the
[zig-utils](https://github.com/zig-utils) libraries.

> Status: in development, tracked in issues. `/route` serves the street costings
> with turn-by-turn directions and alternates, matrices, isochrones and routes from GPS traces.

## Goals

- **Faithful.** The same HTTP API, request and response JSON, error codes and costing options as
  Valhalla, so existing clients work unchanged.
- **Fast.** Exact search guided by potentials customised to each request's costs, a data-oriented
  graph format, one process with a thread per core, zero steady-state allocation.
- **Zero dependencies.** No C libraries, no Lua, no SQLite, no protobuf library.
- **Beyond routing.** Geocoding and search, vector map tiles and traffic as later phases.

## Where to look

| File | What it is |
|---|---|
| [docs/PLAN.md](docs/PLAN.md) | The plan: scoreboard, architecture, phases, verification, risks |
| [docs/design/engine-and-format.md](docs/design/engine-and-format.md) | Design study for the search engine, acceleration and graph format |
| [docs/upstream/valhalla-architecture.md](docs/upstream/valhalla-architecture.md) | Map of upstream Valhalla: modules, tile format, algorithms, build stages, API |
| [docs/upstream/valhalla-perf-issues.md](docs/upstream/valhalla-perf-issues.md) | Upstream's documented performance problems and published numbers |
| [docs/upstream/zig-libs-inventory.md](docs/upstream/zig-libs-inventory.md) | What the zig-utils libraries and Zig std already provide |
| [AGENTS.md](AGENTS.md) | Rules for contributors and coding agents, and how to pick an issue |
| [scripts/issues/](scripts/issues/) | The issue graph as data (outline, bodies, creation and sync scripts) |

## Build

Requires Zig `0.17.0-dev.1857` or newer.

```bash
zig build test
```

```bash
zig build run
```

## Command line

`zr --help` lists commands and shared flags. Use `zr COMMAND --help` for each command's options.
`zr --version` prints the source commit, Zig toolchain and enabled target CPU features.

`zr route '<json>'` dispatches a request in process. To select a different action and read
the request from a file, run `zr --config valhalla.json route --action height --file height.json`.
Successful responses go to stdout. Valhalla error bodies go to stderr with a failing exit code.

### Build a graph bundle

```bash
zr build extract.osm.pbf --output graph --work-dir work --threads 4
zr inspect --verify graph
```

The driver accepts one or more OSM PBF inputs and an optional HGT directory
with `--dem`. It writes stage timing, rows per second, output bytes and peak
RSS to `build-stats.json` in the work directory. The default work directory
is the output path with `.work` appended.

`--from` and `--to` select an inclusive range of stages in dependency order.
For example, stop after enhancement and resume from the elevation checkpoint
boundary:

```bash
zr build extract.osm.pbf --work-dir work --to enhance
zr build --work-dir work --from elevation --output graph
```

The stages run in this order:

```text
read tags node_store edges order assemble enhance elevation turns cold spatial validate finalize
```

Resume uses the completed checkpoints in the same work directory. The last
stage publishes the verified bundle atomically. A repeat can reuse an identical
published bundle, and an existing different bundle is preserved.

### Choose which streets a graph holds

The build reads Valhalla's options from the file that `--config` names:

| Option | Default | What it does |
|---|---|---|
| `mjolnir.include_driveways` | `true` | Without it, private driveways are left out |
| `mjolnir.include_construction` | `false` | Keep streets that are being built |
| `mjolnir.include_platforms` | `false` | Keep the platforms of stations |
| `mjolnir.include_driving` | `true` | Keep streets for motor vehicles |
| `mjolnir.include_bicycle` | `true` | Keep streets for bicycles |
| `mjolnir.include_pedestrian` | `true` | Keep streets for pedestrians |
| `mjolnir.keep_osm_node_ids` | `false` | Keep the ids of the OSM nodes at both ends of a street, for `node_id` in `/trace_attributes` and `osm_node_ids` in the verbose `/locate` |
| `mjolnir.keep_all_osm_node_ids` | `false` | The same for every node along a street |
| `mjolnir.pedestrian_areas` | `false` | Add ways for walking across squares that are mapped as areas, see [Pedestrian areas](docs/design/pedestrian-areas.md) |
| `mjolnir.import_bike_share_stations` | `false` | Connect the stations of bike share schemes to the streets, for `bikeshare` |
| `mjolnir.data_processing.use_rest_area` | `false` | Tell rest areas and service areas from other service roads |
| `mjolnir.data_processing.use_urban_tag` | `false` | Take towns from the tag `urban` of the nodes instead of the density of streets |

A street stays if one of the included ways to travel may use it. Other options than the defaults
make another dataset, so a build does not resume from checkpoints that were made with other ones.

Valhalla takes the streets for the excluded ways to travel out of a finished graph. Here they are
left out from the start, by the access that their tags give. What is worked out from the streets
nearby, such as density and whether a street leads anywhere, therefore counts only those that stay.

`zr inspect BUNDLE` reports a graph bundle's sections, counts and sizes. Add `--verify` to
check every payload checksum, `--edge ID` or `--node ID` to print a record, and `--json` for
machine-readable output.

### Use it without a server

`zig build lib -Doptimize=ReleaseFast` makes a shared and a static library with a
C interface, for programs that ask for routes themselves. See
[docs/api/c.md](docs/api/c.md). [packages/bun](packages/bun/README.md) wraps it for
Bun.

## Configuration

`zr serve --config valhalla.json` reads Valhalla JSON settings. Use
`zr config check valhalla.json` to print the effective settings and the ignored keys. Startup
also lists ignored keys, with each unsupported subtree listed by its parent path.

Environment variables override file values. Use the `ZR_` prefix and uppercase key paths
joined by underscores, for example `ZR_SERVICE_LIMITS_SKADI_MAX_SHAPE=100000` or
`ZR_LOKI_ACTIONS=height,status`. Explicit `serve` flags take precedence over both sources.

`httpd.service.listen` accepts `tcp://*:PORT`, an IPv4 address, or `localhost` in the same
URI form. `timeout_seconds` sets the processing deadline (`-1` disables it), and
`drain_seconds` bounds draining on shutdown. The service uses `service_limits.skadi`,
`additional_data.elevation` and `loki.actions`.

`zig_routing.threads` defaults to one worker per CPU when set to zero.
`request_memory_bytes`, `max_header_bytes` and `max_body_bytes` set the corresponding
server limits. `spare_memory_bytes` (128 MiB) is how much unused memory the server keeps for the threads
of later matrices and isochrones. `bundle_path` names the graph.
`geocode_path` names a geocoding dataset to answer clients of [Photon](docs/api/photon.md) and [Nominatim](docs/api/nominatim.md) from.

A bundle built with `--order nested_dissection` has a hierarchy that guides the search. A set of
costing options needs a metric for it, which is built in the background once the options repeat
within a minute and is kept in `metric_dir` (the bundle by default). `metric_preload` lists request
JSON without locations, such as `{"costing":"auto"}`, to have metrics for from the start.
They come with tables that fill matrices and isochrones. The files are mapped, so the kernel keeps in
memory what is used. `metric_disk_bytes` bounds the files (64 GiB by default) and the ones that were
not used for longest are deleted. `metric_cache_bytes` bounds the memory for building one, and for
those that no file can be written for (8 GiB by default, zero turns metrics off). A server that has
too little of it to build uses only the files that are there: `zr metrics build BUNDLE
'{"costing":"auto"}'` makes them on another machine, for instance the one that builds the bundle.
`metric_threads` sets how many threads build one. Routes cost the same with and without a metric.
Until then the metric of similar options leads the search, scaled down to what the new options pay
at least, or else the straight line to the destination. If there is a file with the metric, the first
request that needs it has it opened and waits for that, for five seconds at most.
`matrix_threads` bounds the threads of one matrix (half of the CPUs by default).

Heavy requests have threads of their own, so that a large matrix keeps no route waiting.
`heavy_threads` sets how many (three quarters of the CPUs by default), and the helpers of a matrix
are among them. Matrices of more than `heavy.matrix_pairs` pairs (100) and traces of more than
`heavy.trace_points` points (1000) are heavy, as are all isochrones, centroids and expansions. Up to
`heavy_queue` of them (64) wait for a thread. Others, and those that would wait past their deadline,
get status 503 with error 198 and `Retry-After`. Light requests are refused the same way once their
worker has been busy for a second without a break, and they waited for at least three others and
half as long as the slowest hundredth of the requests takes. That ends once all requests of a second, refused ones included,
would have fitted in it. `max_wait_ms` sets a fixed limit instead, and zero lets them wait.
Work for a client that closed its connection is given up. With `heavy_threads` at zero every worker runs what
it gets.

`response_cache_bytes` is memory for answers to requests that come again (none by default). An
answer is kept with its request and is sent again only if the path, the query, the body and the live
traffic are the same, so it has the very bytes that were computed for it. Requests for the current
time are never answered that way.

A server that starts reads ahead what the last requests before its stop needed: the streets around
the last `recent_places` places (64 by default, zero turns this off) and their part of the hierarchy.
The files of `metric_preload` come before that, and what all requests need comes after it.
For this it writes every five minutes and at its end which parts of the graph were asked for, each
as the closest crossing to the last place in it and the minute, to `recent-places.bin` in
`metric_dir` (the bundle by default). A graph that a reload brings gets the places of the one before.
This needs a bundle built with `--order nested_dissection`.

A destination that is asked for again gets a guide that later routes to it share, whichever worker
they come to. The search then starts with what the others learned about the way there.
`guide_cache_bytes` is the memory for these guides (256 MB by default, zero keeps none). Routes and
costs stay the same.

A running server changes to a newer bundle on SIGHUP, or on `POST /reload` to the listener that
`zig_routing.admin_listen` names (off by default, in the form of `httpd.service.listen`; keep it
away from the public). `GET /status` there tells which dataset is served. The new bundle is checked
and its `metric_preload` metrics are built beside the old one, then new requests use it at once and
the old one is closed after its last request. If the new bundle is refused, the old one goes on
serving and the reason is logged and returned. Put the new bundle in a directory of its own and make
`bundle_path` a symbolic link that you replace: files that are being served must never be written
to. During a change both bundles are open, and each has its own `metric_cache_bytes`,
`response_cache_bytes` and `guide_cache_bytes`.

A new machine need not copy the bundle first: with `bundle_origin` the server fetches it over HTTP
and answers as soon as it has what the searches read, while the names and shapes still come.
[Bundles over HTTP](docs/design/range-bundles.md)

One server can have the graphs of several regions, listed in `bundles` instead of `bundle_path`:

```json
{"zig_routing": {"bundles": [{"name": "us", "path": "/var/lib/zr/us/current"}, {"name": "dach", "path": "/var/lib/zr/dach/current"}]}}
```

A request goes to the first graph that has all of its places. Where the regions overlap, a place
belongs to the graph with the closest street. No route leads from one graph to another: such a
request gets error 170, so build one bundle of both regions where that matters. Each has metrics,
kept answers and guides of its own, and the limits for their memory apply to each. With a
`metric_dir`, each has a directory of its name in it. SIGHUP and `POST /reload` open all of them
again, one after the other, and `POST /reload?bundle=us` only that one. Requests on the others go on
as before.

`zr refresh` does all of that with newer map data: it downloads the extracts, builds and checks the
bundle, replaces the link and has the server reload. `zr refresh --rollback` goes back.
[Keeping the map data fresh](docs/runbooks/data-refresh.md)

`zr traffic poll BUNDLE CONFIG` keeps the live speeds of a bundle up to date from JSON, CSV and OpenLR feeds.
[Live speeds from feeds](docs/runbooks/traffic-feeds.md)

`GET /metrics` on that listener has the server's counters for Prometheus, and
`zig_routing.log_requests` turns on a log of requests. [Monitoring](docs/runbooks/monitoring.md)

`zr metrics list BUNDLE` shows the files of metrics and tables of a bundle, `zr metrics verify BUNDLE` checks
their contents, and `zr metrics delete BUNDLE --unusable` removes those of an earlier graph or release.

In a build configuration, `zig_routing.build` accepts `inputs`, `dem_dir`,
`work_dir`, `bundle_path`, `order` and `threads`. Command-line values override configuration.

## Profiling

`zr bench URL --corpus FILE --budgets BUDGETS` exits with status 1 when the server takes longer than
the budget file allows. The file sets the median and the 99th percentile in microseconds for an action
and for each phase of it: `wait`, `parse`, `locate`, `search` and `answer`. The server has to run with
`zig_routing.server_timing`, so the times are its own and leave the network out.
[bench/budgets/refused.json](bench/budgets/refused.json) is the budget for requests that are refused.

`zr bench --counters` records cycles, instructions, cache misses and branch misses for the Linux
load-generator threads after warm-up. Its JSON includes totals and counts per completed request.
On PMUs that expose the L1 data load miss event, `l1_data_load_misses` reports it separately.
When counters are unavailable, latency and throughput are still reported and
`client_hardware_counters` is `null`. `zig build bench-lz4` reports the same counters per
checksummed decompression iteration when the hardware supports them.

Profile a bench run with Linux `perf` or macOS `sample`. Build `zr` first, then set `URL` to the
server and `CORPUS` to the request corpus.

```bash
scripts/flamegraph.sh bench.svg -- zig-out/bin/zr bench "$URL" --corpus "$CORPUS" --duration 10s
```

To profile the service itself while the load generator runs separately, use its process ID:

```bash
scripts/flamegraph.sh serve.folded --pid "$PID" 10
```

Use an output path ending in `.svg` for an SVG or `.folded` for folded stacks. Linux must allow
user-space `perf` sampling of the process. On macOS, the command needs to run long enough for
`sample` to attach.

### Compiled costing

```bash
zig build bench-costing -Doptimize=ReleaseFast -- "$bundle" 100000
```

The benchmark runs 1,024 distinct option compilations against the bundle's
actual class table. It measures cache hits in batches of 64 and enforces the
optional median miss limit in nanoseconds. CI uses a 100 µs limit on Utrecht.

| Extract | Classes | Median compile | p95 compile |
| --- | ---: | ---: | ---: |
| Liechtenstein | 931 | 6.0 µs | 6.1 µs |
| Utrecht | 5,159 | 26.6 µs | 30.7 µs |
| Luxembourg 2026-01-01 | 16,153 | 81.2 µs | 90.5 µs |

These ReleaseFast timings were measured on an Apple M3 Pro. Cache storage is
reserved at startup. Equal compiled tables share a 128-bit key, and the
integer lower bounds account for declared cost and speed floors.

### Soak test

`bun bench/soak.ts` loads a server for a day and checks that its memory stays
flat. See [docs/runbooks/soak.md](docs/runbooks/soak.md).

### HTTP echo benchmark

Build the client and the standalone loopback echo server in ReleaseFast:

```bash
zig build -Doptimize=ReleaseFast
zig build echo-server -Doptimize=ReleaseFast
zig-out/bin/echo-server "$PORT" "$WORKERS"
```

In another terminal, generate the request and run the benchmark. Use the same worker and
connection counts for comparative measurements.

```bash
mkdir -p bench/results
printf '/echo\t{"message":"hello"}\n' > bench/results/echo.tsv
zig-out/bin/zr bench "http://127.0.0.1:$PORT" --corpus bench/results/echo.tsv --connections "$WORKERS" --warmup 2s --duration 10s --label zig-routing-echo --commit "$(git rev-parse HEAD)" --out bench/results/echo.json
```

### OSM PBF inflation benchmark

Pass a fetched extract, worker count, and number of passes. The report gives
indexing time, block counts, inflate throughput, and peak RSS.

```bash
zig build bench-osm-pbf -Doptimize=ReleaseFast -- oracle/data/liechtenstein/extract.osm.pbf 4 100
```

## License

MIT. See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the Valhalla attribution.
