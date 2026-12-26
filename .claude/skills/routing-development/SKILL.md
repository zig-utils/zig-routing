---
name: routing-development
description: Develop zig-routing, the zero-dependency Zig port of Valhalla 3.9.3. Use when editing src/search, src/costing, src/graph, src/build, src/geocode, src/narrative, src/snap, src/traffic, src/tiles, src/server, or checking on-disk extern/packed struct layouts, exact-search invariants, and docs/PLAN.md gates A-H.
---

# zig-routing development (Valhalla 3.9.3 port)

`zig-routing` (`zr`) is a faithful, measurably faster, zero-external-dependency
Zig port of Valhalla **3.9.3**. Read [`AGENTS.md`](../../../AGENTS.md) and
[`docs/PLAN.md`](../../../docs/PLAN.md) before modifying code.

## 1. Non-negotiable engineering rules

1. **Zero external dependencies:** Zig `std` and `zig-utils/zig-*` libraries
   only. Never add C libraries, system libraries, Lua, SQLite, or vendored
   third-party code. Docker Valhalla is a test-time oracle only.
2. **Faithful Valhalla 3.9.3 semantics:** Endpoints, JSON shapes, option names,
   ranges, defaults, and error codes must match upstream. Any file ported from
   Valhalla starts with `// Ported from <upstream path>` and ports its upstream
   tests alongside the code.
3. **Exact search only:** Never introduce heuristic pruning that can change the
   returned route/answer. Parity is judged under Valhalla's own cost function
   (gates A through H in `docs/PLAN.md`).
4. **On-disk binary struct discipline:** All on-disk graph/bundle structs must
   use `extern struct` with `packed struct(u32)` or `packed struct(u64)` fields,
   explicit comptime `@sizeOf` / `@offsetOf` assertions, and little-endian
   encoding.
5. **Pinned Zig toolchain:** Match `build.zig.zon` / `deps.yaml`
   (`0.17.0-dev.1857+3c46da14d`). Toolchain bumps are always their own change.

## 2. Subsystem map

- Core routing & costing: [`src/search/`](../../../src/search/), [`src/costing/`](../../../src/costing/), [`src/snap/`](../../../src/snap/), [`src/match/`](../../../src/match/), [`src/accel/`](../../../src/accel/)
- Graph & build pipeline (replaces mjolnir): [`src/graph/`](../../../src/graph/), [`src/build/`](../../../src/build/), [`src/tiles/`](../../../src/tiles/), [`src/elevation/`](../../../src/elevation/), [`src/traffic/`](../../../src/traffic/)
- Geocoding, narratives, and HTTP server: [`src/geocode/`](../../../src/geocode/), [`src/narrative/`](../../../src/narrative/), [`src/api/`](../../../src/api/), [`src/server/`](../../../src/server/), [`src/cli/`](../../../src/cli/)

## 3. Workflow & commits

- Pick the lowest-numbered open issue labelled `ready` (skip `epic`, `blocked`,
  and `needs-human`). Reference the issue with `Closes #N`.
- Push small conventional commits directly to `origin/main` as the human author
  with no `Co-Authored-By` trailers (unless a task specifically requests a PR).
