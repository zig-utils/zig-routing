---
name: valhalla-parity-and-testing
description: Run zig-routing unit tests, Valhalla oracle parity checks, narrative snapshot tests, geocoder/graph/traffic benchmarks, and targeted parser fuzzers. Use when verifying motor/transit costing parity, geocoding quality, bundle assembly, nested-dissection partitioning, or running zig build fuzz -Dfuzz-target=<name>.
---

# Valhalla parity, benchmarks, and fuzzing in zig-routing

## 1. Core test and parity gates

```bash
zig build test
zig build test-geocode-analysis
zig build test-narrative
zig build narrative-fixtures            # check or refresh pinned narrative fixtures
zig build motor-costing-parity          # compare motor costing with Valhalla oracle
zig build transit-costing-parity        # compare transit costing with Valhalla oracle
zig build check-tripleg                 # dump native trip legs for route corpus
zig build check-transit-itineraries     # replay scheduled routes on shared oracle cuts
```

## 2. Build pipeline, geocoder, and traffic checks/benchmarks

```bash
zig build check-osm-pbf
zig build check-edges
zig build check-assembly
zig build bench-osm-pbf -Doptimize=ReleaseFast
zig build bench-node-store -Doptimize=ReleaseFast
zig build bench-partition -Doptimize=ReleaseFast
zig build bench-geocode-analysis -Doptimize=ReleaseFast
zig build bench-geocode-index -Doptimize=ReleaseFast
zig build bench-geocode-query -Doptimize=ReleaseFast
zig build bench-geocode-reverse -Doptimize=ReleaseFast
zig build bench-live-traffic -Doptimize=ReleaseFast
zig build bench-predicted-speed -Doptimize=ReleaseFast
zig build bench-mvt -Doptimize=ReleaseFast
zig build perf -Doptimize=ReleaseFast
```

## 3. Targeted parser fuzzing

`build.zig` exposes 41 named fuzz targets via `-Dfuzz-target=<NAME>`
(`request`, `http`, `photon`, `nominatim`, `polyline`, `lz4`, `dem`, `protobuf`, `config`, `osm-pbf`,
`osm-primitives`, `osm-dense`, `node-store`, `graph-bundle`, `live-traffic`,
`traffic-feed`, `openlr`, `speed-feed`, `gtfs-realtime`, `predicted-speed`, `mvt`, `geocode-bundle`, `geocode-address`,
`geocode-analysis`, `geocode-index`, `geocode-query`, `build-checkpoint`,
`valhalla-tile`, `costing-reference`, `motor-costing`, `range-manifest`,
`http-range`, `download`, `usage-directory`, `speed-config`, `motor-tags`, `admin-index`,
`timezone-geojson`, `timezone-rules`, `datetime`, `dissection-cells`, `recent-places`):

```bash
zig build fuzz -Dfuzz-target=graph-bundle --fuzz
zig build fuzz -Dfuzz-target=dissection-cells --fuzz
```
