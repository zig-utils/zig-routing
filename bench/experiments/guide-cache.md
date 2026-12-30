# Kept guides for destinations that are asked for again

**Decision: keep.** Routes to a place that others went to before start with what those learned. That pays once about a fifth of the routes end at places that were asked for before, and costs nothing measurable if none do. The guides of 20 places took 17 to 22 MB.

A guide holds the exact prices around a destination and the bounds that searches looked up on their way there. The first route to a place throws its guide away. The second fills in one that is kept, and all later ones use it, on any worker. If another route is using it at that moment, the search makes its own.

## Measurement

- Germany from Geofabrik, 28 December 2026: 24,090,300 nodes and 61,222,190 directed edges in nested dissection order.
- 2,000 routes a row between random streets that lie about so far apart as the crow flies. The given share of them ends at one of 20 places instead, picked at random.
- The time holds the whole search on one thread, without snapping and without writing the answer. Each route is searched once more before, so that the streets are in memory. All routes cost the same with and without kept guides.
- A GitHub runner with 4 cores and 16 GB, AMD EPYC 7763. [Run](https://github.com/zig-utils/zig-routing/actions/runs/52568964964)

```sh
zig build bench-potentials -Doptimize=ReleaseFast -- BUNDLE 2000 4 repeated
```

| Mode | km | Routes to the 20 places | Used a kept guide | p50, new guides (ms) | p50, kept | p95, new | p95, kept |
|---|---:|---:|---:|---:|---:|---:|---:|
| On foot | 1 | 0% | 0.0% | 1.30 | 1.31 | 2.22 | 2.23 |
| On foot | 1 | 5% | 2.9% | 1.23 | 1.23 | 2.17 | 2.12 |
| On foot | 1 | 10% | 9.0% | 1.23 | 1.16 | 2.11 | 2.04 |
| On foot | 1 | 20% | 18.4% | 1.16 | 1.05 | 1.95 | 1.95 |
| On foot | 1 | 50% | 48.4% | 1.11 | 0.47 | 1.97 | 1.83 |
| On foot | 1 | 100% | 97.9% | 1.03 | 0.01 | 2.05 | 0.06 |
| On foot | 5 | 0% | 0.0% | 1.42 | 1.42 | 2.44 | 2.43 |
| On foot | 5 | 5% | 4.1% | 1.43 | 1.38 | 2.49 | 2.45 |
| On foot | 5 | 10% | 7.1% | 1.47 | 1.36 | 2.47 | 2.34 |
| On foot | 5 | 20% | 18.1% | 1.42 | 1.23 | 2.30 | 2.29 |
| On foot | 5 | 50% | 46.8% | 1.41 | 0.71 | 2.19 | 2.05 |
| On foot | 5 | 100% | 98.0% | 1.71 | 0.06 | 2.49 | 0.53 |
| Car | 10 | 0% | 0.0% | 1.89 | 1.76 | 3.64 | 3.41 |
| Car | 10 | 5% | 3.7% | 1.73 | 1.75 | 3.07 | 3.20 |
| Car | 10 | 10% | 7.7% | 1.88 | 1.76 | 3.49 | 3.44 |
| Car | 10 | 20% | 18.7% | 1.80 | 1.63 | 3.39 | 3.39 |
| Car | 10 | 50% | 47.0% | 1.85 | 0.99 | 3.33 | 3.17 |
| Car | 10 | 100% | 98.0% | 1.73 | 0.22 | 2.90 | 0.87 |

The row of cars without any repeated place shows how much the machine varies: 7% between two equal runs. So a gain of 5% is certain only from a fifth on, where it is 9 to 13%.

The corpora in `bench/corpora` have random ends, so none of their routes would use a kept guide. How often places repeat is up to the application: many with a shop or an event, few with free searches. `zr_guide_cache_hits_total` in `/metrics` tells, and `guide_cache_bytes: 0` turns it off.
