# E6: matrices from a search per pair

[#161](https://github.com/zig-utils/zig-routing/issues/161) asks whether one
guided search per pair is fast enough for matrices, or whether tables between
cells ([#162](https://github.com/zig-utils/zig-routing/issues/162)) have to
come first.

**Decision: it fails.** The tables come before the other matrix work.

## Numbers

Germany (Geofabrik extract of 28 December 2026, 8.9 GB graph, nested
dissection order) on a GitHub-hosted Linux runner with four cores. The server
could use two of them and 8 GB of memory. Every place takes the streets
within 2 km as candidates, as MapsHQ's requests to Valhalla did.

| Request | Median | 95th percentile | Pass line on 8 cores |
| --- | ---: | ---: | ---: |
| 25x25, car | 269 ms | 672 ms | |
| 50x50 in one city, car | 1,155 ms | 1,777 ms | 100 ms |
| 50x50 in one city, on foot | 832 ms | 862 ms | 100 ms |
| 200x200 in a region, car | 23,976 ms | 23,976 ms | 1,500 ms |

Work is shared by target, so eight cores would take about a quarter of these
times. That is still about three to four times over the line in a city and
four times over it in a region. The server held 0.58 GB of its own memory
and 6.4 GB of mapped files.

The oracle did not run the same requests. On an extract of Denmark, with the
same machine and radius, Valhalla's 25x25 car matrices took 0.9 s at the 95th
percentile and these 0.65 s, far from the five times that the plan asks for.

## Where the time goes

A car cell costs about 2.2 ms of one core in a city and a cell on foot about
0.35 ms. Setting up the potential of a target is shared by all sources and
takes less than 1% of that. The rest is the search itself. Its bound has one
price per road with the cheapest turn into it, so it misses what the turns of
a drive through a city cost, and the search looks at everything that could be
cheaper by that much. Pricing the 256 roads around each target exactly took
half of the labels away in Copenhagen
([#159](https://github.com/zig-utils/zig-routing/issues/159)). A finer node
order gained 5 to 10%.

One search per source that collects all targets was tried as well
(branch `feat/matrix-collect`). It took 25% off city drives and doubled the
time of matrices on foot, so it was dropped.
