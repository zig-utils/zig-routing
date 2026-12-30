# Matrix

Send a JSON request with `sources` and `targets` to `/sources_to_targets`
on a server configured with `zig_routing.bundle_path`.

```json
{"sources":[{"lat":52.07894,"lon":5.11532}],"targets":[{"lat":52.12627,"lon":5.09593},{"lat":52.05361,"lon":5.05060}],"costing":"auto"}
```

`"format": "osrm"` answers with an OSRM table: `sources`, `destinations`,
`durations` in seconds and `distances` in metres. `"format": "pbf"` answers
with the `matrix` of an `Api` message, one row after the other. There a pair
that no street connects has a time and a cost of 100,000,000.

With `"costing":"bikeshare"` a cell is the trip that `/route` finds with
[bicycles of a bike share scheme](route.md#bike-share), and `algorithm` is
`timedistancebssmatrix`.

## Differences from Valhalla

- A pair that no street connects has a null `time` and `distance`, and the
  other pairs are answered. Valhalla does the same when all places lie in
  one block of adjoining quarter-degree tiles. When they do not, for example
  with one place on a distant island, it refuses the whole request with
  error 170. Only a place without any street nearby (171) fails the request
  here.
- `/route` with such places fails as in Valhalla: with 442 when they lie in
  one block, and with 170 otherwise.

## Speed

Matrices without times, shapes, exclusions or linear costs are filled from
tables that are priced once per set of costing options. The first requests
with new options are answered by a search per pair, which is slower and finds
the same cells. The server prices the options listed
in `zig_routing.metric_preload` as soon as it starts. [How it works](../design/matrix-cells.md)

All threads that fill one matrix share a memory limit of
`request_memory_bytes`. A matrix that needs more is refused with status 413.
