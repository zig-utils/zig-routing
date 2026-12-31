# Route

Send a JSON request with `locations` and a `costing` to `/route`, as Valhalla
takes it. The answer is Valhalla's too. This page tells where the choice of the
way differs on purpose.

## Streets for destinations

A sign can close a street to lorries over a certain weight or size unless they
have a destination there. A trip of a lorry that exceeds such a limit

- may start in such streets, and may end in them,
- comes into the zone of its destination once and does not leave it again,
- does not pass through a zone where it neither starts nor ends.

Only if there is no other way does the route pass through. Valhalla's search
does the same in its two passes. Two details differ:

- Only limits that the vehicle exceeds make a zone. A small lorry passes through
  a street with the sign as any car does.
- Matrices and areas keep to the zones as routes do, so a cell of a matrix is
  the route between its places.

Streets that are open to destinations only, whatever the vehicle, such as
`access=destination`, have a penalty of 600 seconds instead. It is charged once
for streets that follow each other. `hgv=destination` counts for lorries, and
`destination @ (Mo-Fr 07:00-19:00)` for trips in that time. Valhalla leaves them
out first and looks again only if it finds nothing, so it may take a much longer
way round than the penalty is worth.

## Limits at the ends

A trip may start and end on a street with a limit that the vehicle exceeds, since
it has to get there somehow. It does not drive through one.

The same goes for a surface that the way to travel refuses, such as bare rock for
a scooter or an `impassable` path on foot. Hiking paths above
`max_hiking_difficulty` stay closed at the ends too.

With `exclude_unpaved`, a trip may leave the unpaved streets where it starts and
come onto those where it ends, however many they are. In between it keeps off
them.

## Park and walk

`"costing":"auto_pedestrian"` drives to a car park and walks on from there. It
takes two locations. The options of the drive are those of `auto`, and those of
the walk those of `pedestrian`.

- A car park is a point with `amenity=parking` on a street, open to cars and on
  foot, and no farther than 2,415 metres from the destination as the crow flies.
  `transit_start_end_max_distance` or `multimodal_start_end_max_distance` of
  `pedestrian` changes that. The server allows from
  `service_limits.pedestrian.min_multimodal_walking_distance` to
  `max_multimodal_walking_distance`, 1 to 10,000 metres.
- The trip is the one of the lowest cost over all car parks. A street costs
  `mode_factor` times as much on foot, 1.5 by default, so people drive nearer
  where they can.
- There is one route, without alternates. A `date_time` gives the times of the
  trip, but does not change the way.
- `/expansion` shows both searches. The walks are found from the destination, so
  their edges lead away from it. No other action takes this costing.

Valhalla's search may in principle walk to the car first. Here a trip starts by
car. Valhalla 3.9.3 reads only the first of the two names of the distance.

## Bike share

`"costing":"bikeshare"` walks to a station of a bike share scheme, rides to
another one and walks on. It rents again where that costs less, and walks all
the way where no ride is worth it. The options of the walks are those of
`pedestrian`, and those of the rides those of `bicycle`. Each has a
`bss_rent_cost`, `bss_rent_penalty`, `bss_return_cost` and
`bss_return_penalty`.

- The graph needs the stations. Build it with
  `mjolnir.import_bike_share_stations`, which is off by default as in Valhalla.
  Without them the trip is a walk.
- A station is a point with `amenity=bicycle_rental`. It is connected to the
  nearest street for walking and to the nearest for cycling, up to 500 metres
  away.
- The trip is the one of the lowest cost over all stations and any number of
  rentals.
- A trip that starts at a station rents there, and one that ends at a station
  returns the bicycle there. Valhalla first walks to the next junction and
  back.
- A place between a station and its street counts as on that street too, as it
  does on foot. Valhalla may take only the connection of the station.
- The turn between a station's connection and its street costs a few seconds
  more or less than on a graph that Valhalla built.
- The instructions say where to rent and where to return a bicycle. With
  `"format":"pbf"` the maneuvers and nodes also have the name, reference,
  capacity, network and operator of the station.
- There is one route, without alternates. A `date_time` gives the times of the
  trip, but does not change the way.
- `/sources_to_targets`, `/optimized_route` and `/expansion` take this costing
  too, and `/isochrone` does not.

Whether a station has bicycles or free docks at the moment is not known.

## Turning round

A vehicle turns round where the street ends for it: at a dead end, and at a gate
or bollard that it may not pass. Valhalla also turns round at the entrance of
streets that lead nowhere else, because its search leaves those out. Here the
vehicle drives in and turns at the end.

Cars and lorries pay for a U-turn over the short link of a dual carriageway, of
up to 8 metres, as Valhalla charges. Motorcycles and scooters do not.

## Walking

`max_distance` of a pedestrian applies to the whole trip. Valhalla applies it to
each of the two halves of its search, so it can answer with a way up to twice as
long.
