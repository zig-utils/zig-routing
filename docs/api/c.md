# C library

The library answers the requests that `zr serve` answers, inside your own
process.

```sh
zig build lib -Doptimize=ReleaseFast
```

This installs `lib/libzig_routing` as a shared and a static library and
`include/zig_routing.h`. Add `-Dtarget` for another system. A program that uses
the static library links the C library and nothing else.

[examples/c/route.c](../../examples/c/route.c) prints the answer to one request:

```sh
cc -Izig-out/include examples/c/route.c -Lzig-out/lib -lzig_routing -o route
```

## Engines and actors

An engine holds the graph, or several, and what is derived from it. Threads share one.
`zr_engine_open()` takes the path of a configuration file, the same as for the
server, and `zr_engine_create()` its text. Settings of the listener are ignored,
and environment variables are not read.

An actor answers one request at a time, so each thread that asks needs its own.
The number of actors that there can be at once is given when the engine opens.
An actor keeps the memory of its largest request until it is freed. An engine
that was freed closes once its last actor is gone.

## Requests

There is a function for each action, such as `zr_route()` and
`zr_isochrone()`. They take the body that a client would post, as JSON or as a
`valhalla.Api` message. `ZR_OK` means that there is a response. Its `status` and
`data` are those of the server, so a request without places gives status 400 and
a body with an `error_code`. The other results have no response, and
`zr_last_error()` has the reason.

Pass each response to `zr_response_free()`, which also accepts an empty one.

## Cancelling

`zr_actor_cancel()` may be called from any thread. The call that is under way
returns `ZR_CANCELLED` soon. So do later calls, until `zr_actor_resume()`. A
request that has not started yet is therefore cancelled too, and one that has
already ended cannot have the next one cancelled, if the actor is resumed before
each new request.

## Versions

`ZR_ABI_VERSION` goes up when programs have to be compiled again. Compare it with
`zr_abi_version()` before anything else.

`zig build test-capi` compares every action with the server, and
`zig build soak-capi -Doptimize=ReleaseFast` asks for a million routes and checks
that the memory does not grow. The header is written from `src/capi.zig` by
`zig build c-header`.
