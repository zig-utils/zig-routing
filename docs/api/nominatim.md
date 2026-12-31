# Nominatim

With a geocoding dataset the server answers in the way of the
[Nominatim API](https://nominatim.org/release-docs/latest/api/Overview/), so
clients of Nominatim work with it. Give them the address of the server with
`/nominatim` at the end. [Photon](photon.md) tells how to build a dataset. One
that was built before `/lookup` existed has to be built again for it.

| Request | What it finds |
| --- | --- |
| `/nominatim/search?q=135+pilkington+avenue,+birmingham` | Places, streets, addresses and points of interest by text |
| `/nominatim/search?street=135+pilkington+avenue&city=birmingham` | An address by its parts |
| `/nominatim/reverse?lat=52.54877&lon=-1.81627` | What is at a point |
| `/nominatim/lookup?osm_ids=R146656,W104393803,N240109189` | OSM objects by their IDs |
| `/nominatim/status` | Whether the server is up |

These parameters of the documentation work:

- `format` as `json`, `jsonv2` or `geojson`. The default is `jsonv2`.
- `addressdetails`, `accept-language` and the header `Accept-Language`
- For `/search`: `q`, `amenity`, `street`, `city`, `county`, `state`, `country`,
  `postalcode`, `limit`, `countrycodes`, `layer`, `featureType`,
  `exclude_place_ids`, `viewbox`, `bounded` and `dedupe`
- For `/reverse`: `lat`, `lon`, `zoom` and `layer`

The formats `xml` and `geocodejson` and `json_callback` get status 400. Outlines,
`extratags`, `namedetails`, `entrances` and `debug` are ignored.

## Where this differs, or the documentation leaves a choice

- `place_id` is a number that holds until the dataset is built again.
- `importance` comes from the kind of a place, its population and whether it has
  a Wikipedia article. It is from 0 to 1.
- `display_name` has the street and the town in the order of the country, then
  the country. Regions between them are only in `address`.
- `address` has one entry for each level: `neighbourhood`, `suburb`, `city`,
  `county`, `state`. A town or a village that is the result itself has its own
  kind, like `village`.
- `boundingbox` is the extent of a street, of a region, or of a town whose
  boundary has the same name. Any other is a box around the point, as large as
  places of this kind are.
- The country, states and cities that `/reverse` finds are boundaries. Their
  coordinates are the middle of their extent. `/search` finds the places instead.
- `/reverse` looks for the nearest thing within 1 kilometre, and then for the
  smallest region around the point. If there is none, it answers
  `{"error":"Unable to geocode"}` with status 200.
- An `amenity` is the name of a place. `[pub]` in `q` lists all of a kind, with
  `viewbox` and `bounded=1`.
- Only the first language counts. A place without a name in it has its local name.
- Words may have typing errors if nothing fits them as they are.
- A request with a mistake gets status 400 and
  `{"error":{"code":400,"message":"…"}}`.

The data is from OpenStreetMap. Show `© OpenStreetMap contributors` with it.
