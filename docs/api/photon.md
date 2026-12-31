# Photon

With a geocoding dataset the server answers in the way of the
[Photon API](https://github.com/komoot/photon/blob/master/docs/api-v1.md),
so clients of Photon work with it. Give them the address of the server with
`/photon` at the end.

```sh
zr geocode build EXTRACT.osm.pbf DATASET
zr geocode index DATASET
```

Set `zig_routing.geocode_path` to that folder and start `zr serve`. No graph is
needed for it. A new dataset takes a restart.

| Request | What it finds |
| --- | --- |
| `/photon/api?q=berl` | Places, streets, addresses and points of interest by text |
| `/photon/structured?city=berlin&street=Unter%20den%20Linden&housenumber=2` | An address by its parts |
| `/photon/reverse?lat=52&lon=10` | What is nearest to a point |
| `/photon/status` | Whether the server is up |

All parameters of the documentation work: `q`, `lat`, `lon`, `zoom`,
`location_bias_scale`, `bbox`, `countrycode`, `limit`, `lang`, `osm_tag`,
`layer`, `include`, `exclude`, `dedupe` and `radius`. Others are ignored.
Without `lang` the header `Accept-Language` counts.

## Where the documentation leaves a choice

- `limit` is 15 by default, and 1 for `/reverse`. More than 50 count as 50.
- `radius` is 1 kilometre by default. If nothing is that near, the answer is the
  smallest region around the point. Its coordinates are those of the request.
- `/reverse` gives the nearest point of a street.
- One of the `osm_tag` that include has to fit, and none of those that exclude.
- The categories are those of OSM, like `osm.tourism.museum`. No other fits.
- Results are the same if the parts of their address are, too. So streets of one
  name in two cities both appear.
- `extent` is west, north, east, south. Only streets have one.
- Properties without a value are left out. `extra` is never there.
- A `lang` that a place has no name in gives its local name.
- Without `street`, `housenumber` and `postcode`, `/structured` looks for the
  smallest region that is named.
- A request with a mistake gets status 400 and `{"message": "…"}`.

The data is from OpenStreetMap. Show `© OpenStreetMap contributors` with it.
