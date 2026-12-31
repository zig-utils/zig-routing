# Keeping the map data fresh

`zr refresh` downloads newer OpenStreetMap extracts, builds a graph from them,
checks it and has a running server use it. Requests go on during all of that.
Run it on a schedule. When the sources have nothing new it fetches only their
checksums.

## Set it up

The server and the command read the same configuration:

```json
{
  "zig_routing": {
    "bundle_path": "/var/lib/zig-routing/current",
    "admin_listen": "tcp://127.0.0.1:8003",
    "metric_preload": ["{\"costing\":\"auto\"}"],
    "build": { "order": "nested_dissection" },
    "refresh": {
      "directory": "/var/lib/zig-routing",
      "sources": ["https://download.example.org/europe/denmark-latest.osm.pbf"],
      "corpus": "/etc/zig-routing/smoke.jsonl"
    }
  }
}
```

| Setting of `refresh` | Meaning |
|---|---|
| `directory` | An existing directory that only `zr refresh` changes |
| `sources` | OSM PBF files over HTTPS or HTTP. Several make one graph |
| `checksum` | `md5` (the default) or `sha256`: the ending of the file beside each source that has its checksum |
| `corpus` | Requests that try out the new graph, in the form that `zr diff` reads |
| `corpus_share` | The share of them that must be answered alike (0.9 by default) |
| `bundle` | The name of this graph for a server with [several](#several-regions) |
| `idle_seconds` | How long a server with a source may stay silent (60 by default) |

What `zig_routing.build` and `mjolnir` say about building a graph applies here
too, except for the inputs, the output and the work directory.

Run `zr refresh` once before the server starts, because `current` has to lead to
a graph. The first run needs no server.

The directory needs room for the extracts, the work files of a build and three
graphs with their metrics. The build uses the memory and threads of the machine
that also answers requests, so bound its `threads`, or give the unit limits as
in the example below.

## What a run does

1. It reads the checksum of every source. Together with the settings of the
   build and the version of the program they name the graph. If that is the one
   in use, the run ends.
2. It downloads the sources. A file with another checksum than the published one
   is deleted, and the run fails. After a failure of the network it tries again,
   five times in all. A download that was complete is not repeated
   by the next run.
3. It builds the graph in `work` and puts it in `bundles` once it is complete.
4. It checks the header and all checksums of the graph.
5. It builds the metrics of `metric_preload`, so that the server finds them.
   Metrics that the old graph has for other options are not carried over. They
   are built again once such requests repeat, so list the options that matter.
6. It puts the requests of the corpus to the old and the new graph. The status
   must be the same, and the length and the time within 5 percent.
   Each of the three must hold for `corpus_share` of the requests it applies to.
   Streets change, so do not ask for all of them. Without an older graph the
   requests must be answered with status 200.
7. It leads `current` to the new graph and sends `POST /reload` to
   `admin_listen`. If the server does not take the graph, `current` leads to the
   old one again.
8. It keeps the graph before as `previous` and deletes older ones.

Whichever step fails, the server goes on with the graph it has. The command says
which step failed and why, and exits with a status other than zero.

Without `admin_listen` the last step only changes `current`. Send the server a
SIGHUP afterwards.

## Several regions

A server with several `bundles` needs a configuration for `zr refresh` for each
region, with a `directory` of its own. `refresh.bundle` names the one that it is
for, so only that graph is opened again:

```json
{"zig_routing": {"admin_listen": "tcp://127.0.0.1:8003", "refresh": {"directory": "/var/lib/zr/us", "bundle": "us", "sources": ["https://download.example.org/us-latest.osm.pbf"]}}}
```

## Go back

```sh
zr refresh --rollback
```

The graph before is in use again within the time it takes to open it. The one
that was left is not taken again until the sources have something newer, so the
schedule can go on.

## Run it on a schedule

[`zr-refresh.service`](systemd/zr-refresh.service) and
[`zr-refresh.timer`](systemd/zr-refresh.timer) are examples for systemd. Change
the user and the paths, then:

```sh
systemctl enable --now zr-refresh.timer
systemctl list-timers zr-refresh.timer
journalctl -u zr-refresh.service
```

Only one run at a time works on a directory. Another one ends with
`RefreshInProgress`.

`zr_dataset_reloads_total` counts the changes of the graph, and `GET /status` on
the listener for the operator names the one in use. See
[Monitoring](monitoring.md).

## Be a good guest

Those who publish extracts pay for the traffic. Ask for them no more often than
they are made, which for most is once a day, and take the smallest that covers
your area. Read the terms of the publisher. The timer in the example waits for a
random time so that not everyone asks at once.

The data is from OpenStreetMap. Show its
[attribution](https://www.openstreetmap.org/copyright) wherever you show results.
