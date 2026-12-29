# Matrices against Valhalla

Gate E of [the plan](../PLAN.md) asks for 99% of the cells within 1% or 5
seconds of Valhalla 3.9.3, and for a cheaper way in the others.

**It passes.** On the same streets no cell out of 269,600 is left without a
cause. A 50x50 matrix takes 9 to 25 ms at the median on four cores, where
Valhalla takes 209 to 1,262 ms.

## Cells

The 200 requests of `matrix-urban.liechtenstein` and `matrix-urban.utrecht` have
10x10, 25x25 and 50x50 random places within 5 km, by car, on foot and by
bicycle. `zr diff --costs` asks both servers for the route of every cell that
differs, and prices Valhalla's with our costing.

| | Valhalla's own graph, imported | Our graph |
| --- | ---: | ---: |
| Cells | 269,600 | 269,600 |
| Within the tolerance | 261,526 | 261,367 |
| Valhalla's own `/route` agrees with us | 7,279 | 7,116 |
| Valhalla's `/route` costs more than ours | 628 | 708 |
| Valhalla matches a place otherwise when asked for it alone | 127 | 119 |
| Valhalla finds no route, but charges the same for ours | 32 | 34 |
| We do not have the way that Valhalla takes | 8 | 28 |
| Valhalla's way costs less | 0 | 228 |

For the imported graph Valhalla searches without its hierarchy, for ours as it
does by default. The last row is 0.08% of the cells. Those come from the graphs,
as there are none on the imported one.

- Most cells that differ are cases in which Valhalla's matrix disagrees with its
  own routes, a known problem
  ([#5811](https://github.com/valhalla/valhalla/issues/5811)). Some of its cells
  take 0 seconds between places that are kilometres apart.
- Valhalla remembers which streets lead nowhere for a whole request, and a place
  is matched to other streets once it knows. So the answer for a pair depends on
  the other places in the request. This was so here as well on imported graphs,
  and 31 cells of Liechtenstein differed from our own `/route`. A place now is matched
  alike whatever else is in the request, and all these cells agree with it.

## Times

One request at a time on a GitHub runner with four cores (Neoverse-N2), median
in milliseconds. The graph is our own, and Valhalla has its hierarchy.

| Matrix | Liechtenstein | Valhalla | Utrecht | Valhalla |
| --- | ---: | ---: | ---: | ---: |
| Car, 10x10 | 3.7 | 38.1 | 4.8 | 128.4 |
| Car, 25x25 | 7.2 | 105.9 | 8.8 | 388.2 |
| Car, 50x50 | 11.2 | 290.6 | 18.1 | 1,261.8 |
| On foot, 50x50 | 9.3 | 208.9 | 25.2 | 903.0 |
| Bicycle, 50x50 | 11.4 | 250.4 | 19.2 | 1,071.3 |

That is 22 to 70 times faster for 50x50, against a target of five times on eight
cores. The server used at most 132 MB of memory during the comparison.

[Run](https://github.com/zig-utils/zig-routing/actions/runs/52595358493)

```sh
bun tools/corpus/generate.ts --only matrix-urban
zr diff http://OURS http://VALHALLA --corpus bench/corpora/matrix-urban.utrecht.tsv --costs
```
