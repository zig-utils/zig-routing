# Soak test

A soak loads a server for a day and tells whether it keeps its memory. Run it
on Linux, on a machine that does nothing else, before a release that changes
caches, reloads or how requests use memory.

```bash
zig build -Doptimize=ReleaseFast
bun bench/soak.ts --bundle /path/to/bundle --corpus oracle/corpora/isochrones.utrecht.txt --out bench/soak/utrecht
```

Give `--corpus` once for each file. `bun tools/corpus/generate.ts` writes the
large ones, with routes, matrices, areas and traces of a dataset. The server
answers on ports of its own, so another one can keep running.

## What it does

- Eight clients send the requests of the corpora in random order without a
  pause. `--connections` changes the number.
- One request in twenty has costing options that nobody asked for before, so
  the metric cache builds and drops metrics all day.
- One request in fifty has a client that hangs up after 1 to 20 milliseconds.
- Every 20 minutes the server changes to a copy of the same bundle, as it does
  for new data. `--reload-minutes` changes that.
- Every minute it writes down the memory of the process, its descriptors
  without open connections, its mappings, the largest request and the bytes of
  each cache.

## Verdict

The first four hours do not count, because the caches fill up. A line is fitted
through the rest. The soak passes if all of this holds:

- The resident memory and the number of mappings grow by less than 1% over the
  rest of the time.
- The number of descriptors does not grow.
- No request fails: none stays without an answer or gets status 500 or more, and
  each gets the same status every time. Those that a client gave up do not count.

`--hours` and `--settle` make a shorter run, which finds faults of the driver
and large leaks but proves little about small ones.

`NAME.json` has the verdict, `NAME.tsv` one row for each minute to plot, and
`NAME.log` what the server wrote. Commit the first two in `bench/soak/`.
