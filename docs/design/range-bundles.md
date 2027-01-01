# Range-fetched bundles

Export a manifest from a verified native bundle and serve its section files
from one immutable HTTP or HTTPS directory. Distribute the manifest through
the same trusted channel as the bundle configuration. The URL may change
while the manifest continues to identify the exact bytes.

```sh
zr bundle-manifest --output MANIFEST BUNDLE
zr fetch-bundle --timeout 10m ORIGIN_URL MANIFEST CACHE_DIRECTORY
```

`CACHE_DIRECTORY` is an existing local directory. The command prints the
completed bundle path under the SHA-256 of the manifest. HTTPS uses the
system trust store and validates the origin hostname through zig-tls. The
origin must support single-range responses with an exact `Content-Range`
and identity content encoding. [HTTP range semantics](https://www.rfc-editor.org/rfc/rfc9110.html#name-content-range)

The version 1 manifest contains the dataset UUID, then section records in
kind order. Each record contains the full mapped file size, its SHA-256
and the SHA-256 of every consecutive 64 KiB extent. The final extent ends
at the file size. These hashes cover headers, padding and payloads.

Cache files are sparse at creation. Each section has a compact persisted
fill bitmap. Reads return a slice after all covering extents verify. One
worker fetches a missing extent while concurrent waiters observe their
own deadlines. The fetcher verifies and writes the bytes before publishing
presence. After restart, remembered extents are verified on first use,
so an interrupted write or damaged cache entry is fetched again. A
completed fill checks each full file and runs the native bundle verifier.

`fetch-bundle` fills the hot sections first and then the others.

## Serving before everything is here

```json
{
  "zig_routing": {
    "bundle_path": "CACHE_DIRECTORY",
    "bundle_origin": "ORIGIN_URL",
    "bundle_manifest": "MANIFEST"
  }
}
```

In `bundles` the same two are `origin` and `manifest` beside each `path`.

The server fetches the sections that searches read before it listens, over
four connections in runs of up to 4 MiB. If that fails it stops with the
error, and the next start goes on from what it has. Names and shapes
(`cold.bin`) are left for later. So are the edge keys, which only the tools
that write speeds read.

A request that needs a name or a shape that is not here fetches its extent.
It waits until its deadline at most, and one transfer never takes longer than
two seconds. If the origin does not answer, the request gets status 504. The
searches themselves never wait for the network.

Meanwhile a worker fetches the rest in runs of 1 MiB. If the origin fails it
tries again every ten seconds. As long as something is missing the directory
has the file `range-incomplete`, and other commands refuse to open it. Without
that file it is a bundle like any other. `/status` with `verbose` and the
operator's `/status` tell how much is here in `fetched_bytes` and
`total_bytes`.

A reload reads the manifest again. If it is the one that is served, nothing
happens. Otherwise the new bundle gets a directory of its own beside the old
one, which can be deleted after the reload.

The places that requests asked for last are warmed at the next start, and
that fetches their names and shapes as well.
