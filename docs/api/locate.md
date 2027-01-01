# Locate

Send a JSON request to `/locate` on a server configured with
`zig_routing.bundle_path`. The CLI uses the same action.

```sh
zr --config CONFIG.json route --action locate '{"locations":[{"lat":52.078937,"lon":5.115321}],"costing":"auto","verbose":true}'
```

The response contains one object per input location. The concise form
reports the way, projected coordinate, side of street and fraction along
each directed candidate. Set `verbose` to include reachability, OpenLR,
and graph edge and node attributes. An off-graph input returns empty
candidate arrays. An input whose graph data cannot be read returns null
arrays and includes a reason in verbose mode.

## Format differences

- In `edge_id`, `node_id` and `edge.end_node`, both `id` and `value`
  hold the unsigned dense index in the configured native bundle.
  `level` and `tile_id` are zero. These IDs can change when rebuilding
  the bundle.
- `bounding_circle` encloses the native edge geometry. Its center is
  the midpoint of the shape's bounds, and its radius is rounded up to
  whole metres.
- The native graph has no hierarchy transitions or per-node elevation.
  Node counts describe native outgoing edges, `transition_count` is
  zero, and `elevation` uses Valhalla's unavailable sentinel of `-500`.
  Unstored named intersections use `false`. Tile-only optional edge
  metadata with no native representation is omitted.
- Each native node array lists unique nodes in the order their first
  incoming candidate appears. Valhalla collects these nodes in an
  unordered set. [Valhalla node serialization](https://github.com/valhalla/valhalla/blob/3.9.3/src/tyr/locate_serializer.cc).
- `live_speed`, `predicted_speeds`, `timed_predicted_speed` and `incidents`
  come from the graph's traffic files. Without them `live_speed` is an empty
  object and `predicted_speeds` an empty array. Live speeds older than five
  minutes count as unknown, as they do for routes.
- `conditional_speed_limits` has the limits of `maxspeed:conditional`, in the
  order of the tag. Limits in miles per hour are converted, which Valhalla
  does not do.
- `osm_node_ids` lists the OSM nodes along the street, or the two at its ends,
  if the graph was built with `mjolnir.keep_all_osm_node_ids` or
  `mjolnir.keep_osm_node_ids`. They follow the stored shape. Connections to
  stations and stops have none.
- `format: "osrm"` selects an [OSRM nearest-style response](https://project-osrm.org/docs/v5.24.0/api/#nearest-service)
  with one nearest waypoint per location and a `NoSegment` error when
  an input cannot snap. Each waypoint uses `[longitude, latitude]` and
  has dense endpoint IDs in `nodes`. The response omits OSRM hints.
  Valhalla 3.9.3 uses its normal locate array for this format option.

## Oracle validation

Use the [Utrecht extract](../../oracle/datasets.tsv) and the
[matching single-level build and import](../experiments/isochrone.md#reproduction).
Run the pinned Valhalla and native HTTP services on those graphs and give
`zr diff` a TSV with `/locate`, a tab and one JSON request per line.
These requests exercise tied junction ordering, removal of an exterior
unreachable candidate, and retention of a fallback with a 300 metre
search cutoff, respectively.

```jsonl
{"locations":[{"lat":52.112579,"lon":5.07434,"radius":30,"search_cutoff":250},{"lat":52.078277,"lon":5.129571,"radius":30,"search_cutoff":250}],"costing":"pedestrian","verbose":true}
{"locations":[{"lat":52.053613,"lon":5.050598},{"lat":52.126265,"lon":5.095931}],"costing":"motorcycle","verbose":true}
{"locations":[{"lat":52.128773,"lon":5.154834,"search_cutoff":300}],"costing":"motorcycle","verbose":true}
```

The Utrecht replay matched the order and identity of 654 edges and 100
filtered edges across 267 input locations. Both projections and fractions
agreed within `1e-6`, and side of street and directional reach counts agreed
exactly. The paired responses also agreed on every format-independent
field, including verbose edge attributes, OpenLR and access restrictions.
The same nodes appeared at every location, with a different presentation
order at 12 locations. [Candidate validation](https://github.com/zig-utils/zig-routing/issues/247).

Gate H passed status, schema and enums on all 122 HTTP requests, and both
error codes matched. An independent build of the same small OSM map
matched the projected point and fraction in both directions. Both engines
reported the 4 m height restriction in the same direction.
[Restriction import](https://github.com/zig-utils/zig-routing/issues/246).
