# Optimized route

Send a JSON request with `locations` to `/optimized_route`, the same as `/route`
takes, and get a route through all of them in the order that takes least time.
The first and the last place stay where they are; all others may move.

```json
{"locations":[{"lat":40.042072,"lon":-76.306572},{"lat":39.992115,"lon":-76.781559},{"lat":39.984519,"lon":-76.6956},{"lat":39.996586,"lon":-76.769028},{"lat":39.984322,"lon":-76.706672}],"costing":"auto"}
```

The answer is `/route`'s, with every location's `original_index` kept from the
request, so a client can tell which place moved where. `"format": "osrm"` keeps
the request's order in `waypoints` instead, and each one's `waypoint_index`
says where it ended up in the trip.

## How the order is found

The travel times between all places come from the same search as
`/sources_to_targets`, and simulated annealing picks the order from them. It
starts from the order given and never picks one that takes longer by those
times. The order is not proven to be the best one. With two or three places
there is nothing to choose, and with four there is only one other order.

With a `date_time`, only the first leg has a known departure, or the last one a
known arrival. That leg uses the traffic of its time, and the others do not.

## Differences from Valhalla

- Valhalla's optimizer starts from a random order; ours starts from the one
  that was asked for, so the same request always answers the same way, and
  a short trip that is already in the best order comes back unchanged.
- `date_time` with `arrive_by` orders the trip around the last place's
  arrival, as `/route` does for a single trip. Valhalla plans every leg by its
  departure instead, even when the request asked for an arrival.
- The limits on pairs and distance are those of `/sources_to_targets`, since
  that is what orders the trip, with `max_matrix_location_pairs` and
  `max_matrix_distance`.
- A place that no route reaches gives error 442, or 170 when the places are on
  roads that do not connect. Valhalla has error 441 for this.
