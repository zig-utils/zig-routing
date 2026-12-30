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
