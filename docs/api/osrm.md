# OSRM format

`/route` and `/trace_route` answer in the format of the
[OSRM HTTP API](https://project-osrm.org/docs/v5.24.0/api/) if a request has
`"format": "osrm"`. The requests stay those of Valhalla.

| Option | What it adds |
|---|---|
| `banner_instructions` | `bannerInstructions` per step: the text, the exit number, the lanes |
| `voice_instructions` | `voiceInstructions` per step, and `voiceLocale` per route |
| `guidance_views` | `guidance_views` for the images of junctions and signs |
| `linear_references` | `linear_references` per route: every edge in the binary OpenLR format, in base64. Valhalla's JSON has them too |
| `recostings` | `duration_<name>` and `weight_<name>` for every route, leg and step, or null for a vehicle that may not go there |
| `shape_format` | `polyline6`, `polyline5` or `geojson`; `no_shape` leaves out the line of the route |
| `filters` with the attribute `incidents` | `incidents` per leg, with the points of its line where each begins and ends |
| `filters` with `shape_attributes.congestion` or `shape_attributes.closure` | the live `congestion` in the `annotation`, and the `closures` of a leg |
| `generalize` | `0` gives an overview of the route that still has every turn |

A trace gives `matchings` instead of `routes`, and `tracepoints` instead of
`waypoints`.

## Differences from Valhalla

- With `"units": "miles"` an alert such as "In 1 mile, turn left" reads out
  the distance in miles. Valhalla reads out the number of kilometres there.
- `ssmlAnnouncement` escapes `&`, `<` and `>`, so that a street name such as
  "A & B Road" is valid SSML.
- Every point of a trace that lies on a matching has a name, the number of
  `alternatives_count`, and its own matching. Valhalla forgets the first two
  for the ends of a leg, and lists only the ends of the trace for an exact
  walk (`edge_walk`).
