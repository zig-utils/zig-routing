# Live speeds from feeds

`zr traffic poll BUNDLE CONFIG` asks speed feeds again and again and writes what
they say to the live overlay of a graph. A server that has the graph open uses
the new speeds from its next request on. `--once` asks each feed once and fails
if one of them does, which is good to try a new configuration.

It runs beside the server, in a process of its own, and ends on SIGTERM.

## The feeds

```json
{
  "feeds": [
    {
      "name": "city",
      "url": "https://example.org/speeds.json",
      "headers": [{ "name": "Authorization", "value": "Bearer ${CITY_KEY}" }],
      "attribution": "City of Example",
      "licence": "CC-BY-4.0",
      "every_s": 60,
      "layout": {
        "format": "json",
        "rows": "data.segments",
        "openlr": "location.line",
        "speed": "speed.kmh",
        "closed": "status",
        "closed_values": ["closed", "blocked"],
        "observed_at": "time"
      }
    }
  ]
}
```

| Setting | What it says |
|---|---|
| `name` | For the reports. Each feed has its own |
| `url` | HTTP or HTTPS, or the path of a file that something else writes |
| `headers` | Sent to that server only. `${NAME}` is an environment variable, so that no key is in the file |
| `attribution`, `licence` | What the licence wants to be said, and which one it is. Both have to be there. Read the licence before you connect a feed: some do not allow what you want to do |
| `every_s` | The pause between two requests, 60 if left out. Not less than what the source allows |
| `timeout_s`, `max_megabytes` | What a document may take, 30 and 64 if left out |
| `traces`, `stops` | See the vehicles below |

A setting with another name is an error.

### Layout

`format` is `json`, `jsonl` (a document on each line), `csv` (`separator` if it
is not a comma; the first row has the names) or `gtfs_realtime`. In JSON, `rows`
is the way to the array, such as `data.0.segments`, and each field is the way to
it from the row.

| Field | What it says |
|---|---|
| `openlr` or `edge_key` | Where it is: a line location of OpenLR in base64, or a [stable edge key](../design/engine-and-format.md) |
| `speed`, `unit` | `kph`, `mph` or `mps`. A row without a speed says nothing, unless the road is closed |
| `congestion`, `congestion_full` | From 0, a free road, to `congestion_full`, 1 if left out |
| `closed`, `closed_values` | The road is closed if the field has one of these values, `true` if left out |
| `observed_at`, `clock` | `iso8601` (without an offset it is UTC), `unix` or `unix_ms`. Left out, a document is as old as its last answer |

A speed of 0 is a queue that stands still. Only `closed` closes a road.

## Where a line is

OpenLR describes a line by a few points with the class, the kind and the bearing
of their street, and the distance to the next one. The sender has another map,
so every point can be on several of our streets. The chain that fits best is
taken, if it fits well enough. `zr traffic match BUNDLE FILE` shows what becomes
of the lines in a file, one on each line.

A line that ends within a street counts for that part of it. An overlay has
room for three parts of a street.

## The reports

Every request leaves a line of JSON:

```json
{"feed":"city","at":1798742707,"result":"fresh","rows":812,"invalid":0,"matched":797,"unmatched":{"unknown_key":0,"invalid_code":0,"no_street":9,"no_way":4,"doubtful":2,"empty":0},"match_rate":0.9815,"examples":["CwRbWyNG9RpsCQCb/jsbtAT/6/+jK1lE"],"streets":2310,"applied":2310,"older_observations":0,"not_drivable":0,"traces":{"traces":0,"points":0},"failures_in_a_row":0,"next_in_s":60}
```

Watch `match_rate`. It falls when the sender goes over to another map, or when
the graph is of another region. `unmatched` says why, and `examples` has a few
of the locations.

## When something goes wrong

- A feed that cannot be had or read is asked less often: the pause doubles, up
  to 15 minutes. `Retry-After` is followed, up to a day. Other feeds go on.
- Speeds are forgotten after `--max-age` seconds, 300 if left out. A feed that
  is slower than that needs a higher one. The server goes by the same number: it
  uses no speeds if nothing was written for so long.
- The server can be started first. It looks for live speeds every second and
  writes a line to its log when it has found some.
- When a [refresh](data-refresh.md) replaces the graph, the poller and
  `zr traffic serve` go on with the new one after a few seconds. Give them the
  same path as the server, the link `current`. They ask every feed again for its
  whole document, no sooner than it is due.
- `ETag` and `Last-Modified` are sent back, so a document that did not change is
  not sent again. Without `observed_at` its speeds count as new.
- A document in which no row can be read counts as a failure, and so does a page
  of a proxy. What was known stays until it is too old.

## How fast routes are found

A search is guided by what each street costs at least. For routes with a time,
the server keeps the highest speed of every street: its usual one, the peak of
its weekly speeds, and any live speed above those that it has seen, with an
eighth on top. These limits only go up until the graph is replaced. They are kept
if the server has metrics, and take a byte for each edge.

- The server looks at every update within a second or so. Until then routes are
  guided by a metric for any speed. They are the same routes, found more slowly.
- An update that only has jams changes no limit, and the metrics stay in use. One
  that raises a limit needs new metrics. As with new costing options they are
  built once two requests have asked for them within a minute.
- Each set of limits has its own files in the metric directory. The oldest are
  deleted when `metric_disk_bytes` is reached.

A feed with speeds that no car drives makes the limits, and so the searches,
worse until the next refresh. `zr_metric_cache_built_total` keeps rising if a
feed raises limits again and again.

## Vehicles

A feed of GTFS-realtime says where vehicles are, not how fast a street is.
With `"layout":{"format":"gtfs_realtime"}` their positions are put together into
traces and added to the file that `traces` names. `zr traffic learn-predicted`
learns the weekly speeds of streets from it, see
[the experiment](../experiments/historical-speeds.md). A trace ends when the
vehicle was not seen for three minutes. Buses stop where cars do not, so such
speeds are on the low side.

Trip updates say when a trip was at its stops. With `stops`, the `stops.txt` of
the timetable, each way from one stop to the next is a trace too, once it is over
and if it is at least 300 metres long.

Move the file away before it is learned from. The next traces make a new one.
