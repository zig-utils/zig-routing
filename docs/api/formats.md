# Response formats

`/route` and `/trace_route` answer in the format that `format` names:

| `format` | Response |
|---|---|
| `json` | Valhalla's JSON, the default |
| `osrm` | [JSON as OSRM writes it](osrm.md) |
| `gpx` | The best route as a GPX file: the points of its line, and its intersections named after their OpenStreetMap way |
| `pbf` | An `Api` protobuf message |

`/isochrone` and `/trace_attributes` can answer with a message too. With any
other format, an endpoint answers in JSON and adds warning 211.

A failed request is answered in the format it asked for. GPX has no way to
describe a failure, so those requests fail in JSON.

## Protobuf requests

Send an `Api` message with the header `Content-Type: application/x-protobuf`.
Its `options` say the same as the fields of a JSON request and get the same
checks and defaults. The path names the action, and `options.action` does if
the path has none.

`options.pbf_field_selector` chooses the parts of a response in the `pbf`
format: `options`, `trip`, `directions` or `isochrone`. Without it, `/route`
and `/trace_route` give the directions, `/trace_attributes` the trip and
`/isochrone` its lines. Warnings are always part of `info`.

## Differences from Valhalla

- The options in a response are the ones that were sent. Valhalla fills in
  its defaults.
- A message with an infinite number, or one that is not a number, fails with
  error 103.
- `info` has no `is_service` flag and no timings.
- The matrix, `/locate` and `/status` do not answer with a message yet.
