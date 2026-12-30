# Centroid

Send a JSON request with two or more `locations` to `/centroid`, the same as
`/route` takes, and get the place where they can all meet, with a route from
each of them to there.

```json
{"locations":[{"lat":52.103948,"lon":5.06813},{"lat":52.106126,"lon":5.101497},{"lat":52.095273,"lon":5.115891}],"costing":"bicycle"}
```

The meeting place is the middle of a street: the one for which the highest cost
that any of the places pays is the lowest. The answer is `/route`'s. `trip` is
the route from the first place, and `alternates` has the routes from the
others in the order of the request. Each one starts with its place's
`original_index` and ends at the meeting place. `"format": "pbf"` has the same
routes. Any other format gives JSON with warning 211.

## Limits

`service_limits.centroid` allows 5 locations and 200 km between any two of them
unless the configuration says otherwise. These apply in place of the limits of
the costing. More locations give error 150, and a longer distance 154.

## Differences from Valhalla

- Valhalla searches from all places at the same time in one queue. We search
  from one after another, up to a common cost that doubles until they meet.
  The rule for the meeting place is the same.
- `date_time` with `arrive_by` gives error 107, since the arrival is at a place
  that nobody knows yet.
