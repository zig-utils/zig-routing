# Matrices from tables between cells

A search per pair is too slow for city matrices
([E6](../experiments/matrix-v1.md)). The hierarchy of the engine cannot give
exact prices either, as it knows no turns. So matrices use a second
structure: nested cells of streets, with a table of the cheapest ways between
the borders of each cell. The idea is that of Customizable Route Planning
(Delling, Goldberg, Pajor and Werneck).

## Cells

`src/accel/cells.zig` cuts the cells from the elimination tree of the node
order, so no other partition is needed. A cell of a level is the largest
subtree within the level's size: 128 nodes, then 1,024, 8,192, 65,536,
524,288 and 4,194,304. Separators join the cell that most of their edges
lead to, and scraps join a neighbour. Nodes that a connector of zero length
joins stay together, because a restriction on a connector can belong to the
edge before it.

## Ports and tables

A port is an edge that leads from one cell into another, together with the
restrictions that are under way on it. A table has a row for each port into a
cell and a column for each port out of it. Its entry is the price of the
cheapest path between the two inside the cell: from the end of the first edge
to the end of the second, with every turn, restriction and closed street
priced by the search's own code (`src/search/steps.zig`). Prices of paths
that meet at a port can therefore be added, and the sum is exact.

`overlay.customise` fills the tables of a costing. The lowest cells are
searched street by street, and every larger cell over the tables of the cells
in it. `overlay.update` prices only the cells around changed edges.

## The search

`src/search/sweep.zig` lets prices climb the levels from both sides.

1. In the lowest cells, small searches find the ways from every source to the
   ports out, and to every target from the ports in.
2. A level higher, every source drives on over the tables of the cells
   within its next larger cell. There it meets the targets of those cells at
   their ports in. What leads out of the larger cell is kept for the next
   level.
3. If a source can still improve a price beyond its larger cell, the prices of
   the targets climb as well, and step 2 repeats a level higher. Above the
   largest cells there is only the whole graph.

A source stops when its cheapest way out costs more than its dearest target.
Matrices within a city so never leave its cells.

Three kinds of pairs still get a search of their own: a source at the end of
the very edge on which the target lies, places whose only streets do not
match the requested heading or side, and walks beyond half of the longest
distance a walker accepts. Requests with a departure or arrival time,
shapes, exclusions or linear costs use the search per pair for all cells.

## Isochrones

The same tables speed up `/isochrone`. The search climbs from the origins as
above and then comes down again. A search over the tables of the cells
within a larger one tells when each of them is entered, from the whole graph
down to the lowest cells. In a lowest cell every street is searched and
painted. Threads share the cells, each paints a grid of its own, and the
minimum of the grids is the answer. `docs/experiments/isochrone.md` has the
measurements and says which requests still search all streets.

The grids and lists of all threads count against `request_memory_bytes`
together, as they do for a matrix.

## Numbers

`zig build bench-matrix -- <bundle>` compares both ways to fill a matrix.
Denmark (2.5 million nodes), four threads of a GitHub-hosted runner:

| Matrix, by car | Search per pair | Tables |
| --- | ---: | ---: |
| 50x50 within 10 km | 105 to 998 ms | 8 to 13 ms |
| 100x100 within 50 km | 6.4 to 7.7 s | 21 to 22 ms |
| 200x200 within 100 km | 27.1 s | 56 ms |
| 1000x1000, whole country | | 293 ms |

No cell differs by more than the rounding of single-precision sums. For the
largest matrix ten rows were compared.

The cells of Denmark are found in 0.3 s when the first tables are asked for.
Tables for a car take 0.7 s and those for a walker 1.4 s, and 50 MB each.
They live in the metric cache under a key of their own: unlike the bounds of
the hierarchy, exact prices also depend on what a costing only forbids, such
as the height of a truck.

## Files

Tables grow with the graph: a set of options takes 938 MB for Germany. So they
are files that are mapped, `tables-<key>.bin` beside `metric-<key>.bin`, and
the cells with their ports are in `border-<graph>.bin`. The kernel can drop
their pages when memory is short. They are priced right in the mapped file,
one level after the other, so building them needs little memory either:
12 bytes for each port and thread. The disk space is taken first, as a full
disk would otherwise stop the process while it writes to the mapping.

The prices of a cell lie together, first all costs, then all times, then all
lengths. A search reads one row of each.

All three kinds of files name the graph by the hashes of its sections, and the
versions of what computed them. Files of another graph or release are written
again. Metrics and borders are read once as a whole to check them. Tables are
not, like the sections of the graph, and `zr metrics verify` does it.
