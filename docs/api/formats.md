# Response formats

`/route` and `/trace_route` answer in the format that `format` names:

| `format` | Response |
|---|---|
| `json` | Valhalla's JSON, the default |
| `osrm` | [JSON as OSRM writes it](osrm.md) |
| `gpx` | The best route as a GPX file: the points of its line, and its intersections named after their OpenStreetMap way |
| `pbf` | An `Api` protobuf message |

`/isochrone` and `/trace_attributes` can answer with a message too, and
`/sources_to_targets` with a message or a table in the OSRM format. With any
other format, an endpoint answers in JSON and adds warning 211.

A failed request is answered in the format it asked for. GPX has no way to
describe a failure, so those requests fail in JSON.

## Protobuf requests

Send an `Api` message with the header `Content-Type: application/x-protobuf`.
Its `options` say the same as the fields of a JSON request and get the same
checks and defaults. The path names the action, and `options.action` does if
the path has none.

`options.pbf_field_selector` chooses the parts of a response in the `pbf`
format: `options`, `trip`, `directions`, `matrix` or `isochrone`. Without it,
`/route` and `/trace_route` give the directions, `/trace_attributes` the trip,
`/sources_to_targets` the matrix and `/isochrone` its lines. Warnings are always part of `info`.

## Differences from Valhalla

- The options in a response are the ones that were sent. Valhalla fills in
  its defaults.
- A message with an infinite number, or one that is not a number, fails with
  error 103.
- Truck options such as `"low_class_factor": 0.1` can make small roads cost less
  than nothing. Valhalla searches with them. Here every endpoint that needs the
  costs fails with status 400 and error 197, since driving to and fro would
  make any route cheaper.
- `info` has no `is_service` flag and no timings.
- The places of a leg are the ones that were sent as well, without the
  defaults that Valhalla adds. They have no `time`, which Valhalla fills with
  -1, and no `bounding_circle`.
- `leg_id` and `leg_count` are filled in, which Valhalla leaves empty. So is
  the `waypoint_index` at the ends of a leg that was walked exactly.
- Only a place that a leg passes has a `leg_shape_index` and a
  `distance_from_leg_origin`. Valhalla also gives them to the last place of a
  leg, but with the values for the end of its first street.
- `trip` has a `summary` in `/trace_attributes` as well.
- A matrix with a `shape_format` answers with shapes on foot and by bicycle
  as well. Valhalla does too, and warns (207) that it would not.
- `/locate` does not answer with a message yet.
- Where a trace turns back in the middle of a street, `/trace_attributes` has
  the driven part of it, once in each direction. Valhalla lists the whole street
  twice. The matched ways and the line of `/trace_route` are the same.

## Recostings

`recostings` lists other vehicles, or other options for the same one, and a
route or a matched trace then says what each of them needs for the same way:
`time_<name>` in Valhalla's JSON, `duration_<name>` and `weight_<name>` in the
OSRM format, and `recosts` at every node of the protobuf trip. A vehicle that
may not take the way gets null.

- The JSON tells the time of every vehicle for a maneuver. Valhalla takes the
  start of the maneuver from the first vehicle for all of them.
- After a place that a leg passes (`through`, `via`), every vehicle goes on
  with its own clock.

## Heights along a route

`elevation_interval` asks for the height of the ground at every so many
metres (up to 1000): `elevation_interval` and `elevation` in every leg of
`/route` and `/trace_route`, and beside the edges of `/trace_attributes`. With
`"units": "miles"` both are in feet.

The heights come from the same tiles as those of `/height`, and are read when
the route is made. Valhalla reads them from its graph, which has them rounded
to a quarter of a metre. Bridges, tunnels and ferries go straight from one end
to the other. A height that the server does not know is -500.
