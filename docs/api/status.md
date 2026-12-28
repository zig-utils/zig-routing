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
| `warnings` | array | Parts of the request that were ignored or changed. |

`"format": "pbf"` gives the same as Valhalla's `Status` message, which has no
place for `attributions`. Every other format gives JSON.

## Differences from Valhalla

- `bbox` is a collection of one box, or of two across the antimeridian.
  Valhalla draws the outline of its tiles there and gives each connected part a
  colour.
- `attributions` is our own.
