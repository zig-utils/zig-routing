# Pedestrian areas

A square is often mapped as an area: a closed way with `highway=pedestrian` and
`area=yes`, or a multipolygon with `highway=pedestrian`. Such an area is not a
street, so by default a graph does not have it, as with Valhalla. A walk goes
round the square on other streets, or there is none.

With `mjolnir.pedestrian_areas` the build adds ways that lead across.

## What is added

- The entrances are the corners of the boundary where a street for
  pedestrians ends or another area begins.
- The ways go in straight lines from one entrance to another, and round the
  corners and holes in between. They never leave the area.
- Not every pair of entrances gets its own way. There are enough that no walk
  from one entrance to another is more than 10% and half a metre longer than
  the shortest one inside the area.
- Paths that are mapped inside the area count. Ways are added where the paths
  alone would be a detour.
- Where two of the ways cross there is a junction.
- The ways have the name and the access of the area. Their way id in answers is
  that of the way around it, and for a multipolygon that of the first outer one.

The ways are the same with any number of workers. The option is part of the
identity of a dataset.

## Limits

- An area with more than 128 entrances gets ways across between 128 of them.
  The others lead along the boundary to the nearest one.
- A boundary with more than 1,024 inner corners is made simpler first.
- A place inside an area is matched to the nearest way across.
- A path that ends inside an area without touching its boundary or another
  path is not connected.
- An area whose boundary is not closed in the extract is left out. This
  happens at the edge of an extract.
- The ways have no OSM node ids, as no OSM node is on them.

## What Valhalla does differently

Valhalla 3.9.3 has the option under the same name. Its ways follow the middle
line of an area, which bends on an open square. Small areas get a walkable edge
instead, and an area with a mapped path inside gets nothing. The ways of a
relation have no name.
