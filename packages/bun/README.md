# zig-routing for Bun

Routes, matrices, isochrones and map matching inside your Bun process, without
a server in between.

```ts
import { Router } from 'zig-routing'

await using router = new Router({ config: 'valhalla.json' })

const { trip } = await router.route({
  costing: 'bicycle',
  locations: [{ lat: 47.139, lon: 9.522 }, { lat: 47.166, lon: 9.509 }],
})
console.log(trip.summary.time, trip.legs[0].maneuvers)
```

`config` is the path of the file that `zr serve` takes, or an object with the
same content. It names the graph under `zig_routing.bundle_path`.

There is a method for each endpoint: `route`, `optimizedRoute`, `matrix`,
`isochrone`, `locate`, `height`, `traceRoute`, `traceAttributes`,
`transitAvailable`, `expansion`, `centroid`, `status` and `tile`. They take the
JSON of the HTTP API as an object. `format` decides the type of the answer:
`osrm` gives an object, `gpx` a string and `pbf` a `Uint8Array`.

## Threads

Requests run on worker threads that share one graph, `workers` of them at once,
and others wait. `callSync('route', request)` answers on the thread that calls
it. That saves the way to another thread, but nothing else runs meanwhile.

`send()` and `sendSync()` take and give text or bytes, whatever the status. Use
them to pass an answer on without reading it.

## Cancelling

```ts
await router.route(request, { signal: AbortSignal.timeout(500) })
```

The promise rejects at once, and the search stops soon after.

## Errors

A refused request throws a `RouterError` with the `status`, the `code` of
Valhalla, such as 442 if there is no path, and the whole `body`.

## Libraries

The package brings the library for Linux and macOS on x64 and arm64.
`bun run prebuild` builds all four with Zig, and `bun run prebuild linux-x64`
one of them. To use another one, set `library` or `ZIG_ROUTING_LIBRARY`.

## Tests

```sh
zig build lib capi-fixture -Doptimize=ReleaseFast
cd packages/bun && bun install && bun test && bun run typecheck
```
