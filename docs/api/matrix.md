# Matrix

Send a JSON request with `sources` and `targets` to `/sources_to_targets`
on a server configured with `zig_routing.bundle_path`.

```json
{"sources":[{"lat":52.07894,"lon":5.11532}],"targets":[{"lat":52.12627,"lon":5.09593},{"lat":52.05361,"lon":5.05060}],"costing":"auto"}
```

## Differences from Valhalla

- A pair that no street connects has a null `time` and `distance`, and the
  other pairs are answered. Valhalla does the same when all places lie in
  one block of adjoining quarter-degree tiles. When they do not, for example
  with one place on a distant island, it refuses the whole request with
  error 170. Only a place without any street nearby (171) fails the request
  here.
- `/route` with such places fails as in Valhalla: with 442 when they lie in
  one block, and with 170 otherwise.
