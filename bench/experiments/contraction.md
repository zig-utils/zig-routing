# Contraction and pricing of Germany

`zig build bench-contraction -- <bundle> [threads]` contracts the graph of a bundle again,
compares it with the stored contraction, and prices it with one, two and more threads.

[Measured](https://github.com/zig-utils/zig-routing/actions/runs/52503193955) on the Geofabrik
extract of Germany of 28 December 2026, in nested dissection order, on a GitHub runner with
4 CPUs of an AMD EPYC 9V74 and 16 GB.

| Nodes | Edges | Arcs | Arcs per node | Levels | Contracted in |
|---|---|---|---|---|---|
| 24,090,300 | 61,222,190 | 129,246,448 | 5.37 | 2,453 | 11.0 s |

| Costing | 1 thread | 2 threads | 4 threads |
|---|---|---|---|
| auto | 18.6 s | 9.8 s | 7.3 s |
| pedestrian | 20.3 s | 10.7 s | 8.2 s |

These are second rounds, but the first ones differ by less than 2%. All thread counts give the
same prices. The runner does not say whether its 4 CPUs are 4 cores or 2 with two threads each.
The process took 4.9 GB at its peak, which includes the parts of the graph it had read.
