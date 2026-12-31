# Status

`/status` answers with the version of the server, the age of its graph as Unix
time, and the actions it serves. It reads no part of the graph that may be on
the disk, so it is cheap enough for a health check.

```json
{"version":"0.1.0","tileset_last_modified":1767225600,"available_actions":["route","locate","status"]}
```

With `"verbose": true` it also tells what the graph has data for. The server
only does so with `service_limits.status.allow_verbose` in its configuration,
and otherwise leaves the request's wish out without an error.

| Key | Type | Meaning |
| --- | --- | --- |
| `has_tiles` | bool | A graph is loaded. |
| `has_admins` | bool | It knows countries and states. |
| `has_timezones` | bool | It knows time zones. |
| `has_live_traffic` | bool | Current speeds are loaded. |
| `has_transit_tiles` | bool | It has stops of public transport. |
| `osm_changeset` | integer | The dataset ID of the graph. Missing without one. |
| `bbox` | object | The extent of the graph as GeoJSON. |
| `attributions` | array | Credits that the graph's data asks for, besides OpenStreetMap's. |
| `bundles` | array | For each graph its `name` (empty if the server has one), `tileset_last_modified`, `osm_changeset`, `bbox` and `resident_bytes`. |
| `warnings` | array | Parts of the request that were ignored or changed. |

A server with several graphs tells what any of them has, their boxes together,
and the age of the oldest. It leaves out the `osm_changeset` beside them.

`resident_bytes` has for each section of a graph how much of its file is in the
server's memory. The server counts pages for it, 262,144 for each gigabyte of
the graph, so ask for the verbose status when you want to look and not in a
health check.

`"format": "pbf"` gives the same as Valhalla's `Status` message, which has no
place for `attributions` and `bundles`. Every other format gives JSON.

## Differences from Valhalla

- `bbox` is a collection of one box, or of two across the antimeridian.
  Valhalla draws the outline of its tiles there and gives each connected part a
  colour.
- `attributions` and `bundles` are our own.
