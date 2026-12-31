# Upstream's geometry tests

Which of the tests of Valhalla 3.9.3 for `src/midgard` run against our geometry, and which do not
apply. A ported test checks the same property, with upstream's input where that fits. Our points
are always places on the globe in `f64`, so planar shapes became small ones near the equator, and
the variants of a test for other number types have one counterpart.

| Upstream file | Ours | Not ported, and why |
| --- | --- | --- |
| `aabb2.cc` | `src/geo/aabb.zig` | Setters and constructors of the class |
| `distanceapproximator.cc` | `src/geo/point.zig` | |
| `encode.cc` | `src/geo/polyline.zig` | |
| `gridded_data.cc` | `src/geo/gridded.zig` | |
| `hilbert.cc` | `src/geo/grid.zig` | `TileCornersAndClamping`: we order places on one curve over the world, not one per tile |
| `linesegment2.cc` | `src/geo/polygon.zig` | `TestPolyIntersect`: a line is cut by a box or a polygon there, which has tests of its own |
| `pointll.cc` | `src/geo/point.zig` | |
| `polyline2.cc` | `src/geo/line.zig` | `TestClip`: `src/geo/aabb.zig` clips lines, with tests of its own |
| `tiles.cc` | `src/geo/grid.zig` | The planar grids. `test_random_linestring` is a comparison with a plain search on random lines here too |
| `util_midgard.cc` | `src/geo/line.zig`, `src/geo/polygon.zig` | See below |
| `ellipse.cc` | none | The class only lists the tiles in an ellipse. We list tiles by box |
| `obb2.cc` | none | Nothing but its test uses the class |
| `point2.cc`, `vector2.cc` | none | Planar points and vectors have no type of their own here |
| `pointtileindex.cc` | none | Generalizing a contour looks its points up in a sorted list. The results are tested with `PeuckerSelfIntersectionTest1` and `2` |
| `sequence.cc` | none | The build keeps its intermediate data in files with a format of its own, tested in `src/build` |

Of `util_midgard.cc`, these are left out:

- `TestRangedDefaultT`, `TestGetTime`, `AppxEqual`, `TestClamp`, `TestSimilarAndEqual`, `ToFloat`,
  `ToInt`, `Enumerate`, `MemoryStatus`: helpers of C++ that Zig's standard library or a single
  expression replaces.
- `TestGetTurnDegree`: `turnDegree` in `src/narrative/enhanced.zig` is one line, tested through the
  maneuvers.
- `TestExpandLocation`: there is no such function here.
- `TestTangentAngleOnSegment`: limits the tangent to one segment, which we never ask for.
- `TriangleContains`: private to generalizing a contour, tested through it.
- `Base64`: `std.base64`.
- `SequenceSort`: as `sequence.cc`.
