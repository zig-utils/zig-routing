# Instructions and traces against Valhalla

Gate D of [the plan](../PLAN.md) asks that at least 95% of the comparable routes
have the same maneuvers and street names as Valhalla 3.9.3. Gate G asks that at
least 99% of the traces are matched to the same streets, and gate H that the
answers have the same keys, types and values.

**They pass.** Whenever both take the same way, every maneuver, name and
instruction is the same.

## Routes

The requests are the routes by car, on foot and by bicycle of the Liechtenstein
and Utrecht corpora, the car routes once more for lorries, and Valhalla's own
sample requests. They ask for German, French, Dutch or English at random. Both
servers have the same graph, which `zr import-valhalla` read from Valhalla's
tiles, and Valhalla searches without its hierarchy.

| | Liechtenstein | Utrecht |
| --- | ---: | ---: |
| Requests | 1,240 | 1,013 |
| Refused by both, with the same error | 44 | 183 |
| Refused by Valhalla only | 0 | 4 |
| Same way | 1,158 | 812 |
| ... with the same maneuvers, names and instructions | 1,158 | 812 |
| ... with the same GPX file | 1,158 | 812 |
| Another way at the same cost | 38 | 14 |

So 96.8% and 98.3% of the routes that both found are the same, and ties are the
only others. Valhalla finds no route (error 442) for four
trips by bicycle that ours finds.

What else differs in the answers:

- Valhalla says "1.5 Kilometer" in German. Ours says "1,5 Kilometer", and has
  the comma in the other languages that write one as well.
- Valhalla adds warning 401 when its first search had cut off too much. Ours
  does not cut anything off, so there is nothing to warn about.
- The cost of 24 legs differs, most of them with hardly any length.
- The country codes and lanes of the OSRM format are only in Valhalla's answers
  here, because the import does not carry them over. Graphs that we build have both.

## Traces

652 traces of Liechtenstein and 492 of Utrecht, made from routes with points
that are a few metres off, by car, on foot and by bicycle.

- With `map_snap`, `/trace_route` draws the same line with the same maneuvers for
  all 1,144.
- `/trace_attributes` names the same streets in the same order for all 1,144.
  1,058 are the same in every edge. In the others the traveller turns back in the
  middle of a street, and
  [the length of that street differs](../api/formats.md#differences-from-valhalla).
- With `edge_walk`, which needs a trace that lies exactly on the streets,
  Valhalla fails with error 443 on 8 traces of Utrecht that ours can walk.
  Of the others, 19 have another line, because a trace that starts or ends
  exactly at a crossing repeats a point there. Ours repeats the first point where
  Valhalla does not, and Valhalla repeats the last one where ours does not. The
  heading of that last street without a length also makes the arrival "on the
  left" instead of plain in 3 of them.

[Run](https://github.com/zig-utils/zig-routing/actions/runs/52677568207)
