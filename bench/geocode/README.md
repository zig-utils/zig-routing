# Search corpora

Queries for a geocoder, each with the place that it is for. `zr geocode eval`
asks them and counts how often that place comes first or among the first
three:

```sh
zr geocode build luxembourg-260101.osm.pbf places
zr geocode index places
zr geocode eval places --corpus bench/geocode/luxembourg.jsonl --misses misses.jsonl
```

It prints a JSON report: the share of queries with the right place on top
(`top1`) and in the first three (`top3`), the mean reciprocal rank in the first
ten (`mrr`), how far the first answer is from the place, and how long the
answers took, one after another. `--misses` lists the queries whose place was
not in the first three, with what came instead.

Give the URL of a server to ask another geocoder. Run Photon and Nominatim
yourself for that, on the same OSM file. Their public servers do not allow bulk
queries.

```sh
zr geocode eval http://127.0.0.1:2322 --api photon --corpus bench/geocode/luxembourg.jsonl
zr geocode eval http://127.0.0.1:8088 --api nominatim --corpus bench/geocode/luxembourg.jsonl
```

## Where the queries come from

[tools/corpus/geocode.ts](../../tools/corpus/geocode.ts) draws them from the
names and addresses of an OSM file, and shares no code with the geocoder. The
`hard` ones are written by hand in
[hard.ts](../../tools/corpus/hard.ts). Nobody has typed them into a map, so
there is no personal data in them.

| Kind | What it is |
| --- | --- |
| `address` | A house in the order of its country, with or without the postcode and commas |
| `street` | A street and its city |
| `place` | The name of a city, village or quarter |
| `poi` | A shop, a museum, a station and its city |
| `postcode` | A postcode, half of them with the city |
| `misspelt` | A name with one letter too many, wrong, missing or swapped |
| `partial` | The first 60 to 90% of a name that nothing else begins with |
| `hard` | Abbreviations, short names, other languages, missing accents |

A query is only taken if it can mean one place. Two shops of a chain in one
city, or two streets that begin with the same letters, are left out.

## Format

One JSON object per line:

| Field | Meaning |
| --- | --- |
| `q`, `kind` | The query and its kind |
| `osm` | The OSM objects that are right, like `W12` |
| `name` | Or: a result with this name |
| `street`, `number` | Or: a result with this street and house number |
| `postcode` | Or: a result with this postcode |
| `box`, `within` | The last three count within so many metres of west, south, east, north |

The second way is there because geocoders join the objects of one place in
different ways. Photon answers a street with one of its ways, and Nominatim
answers a village with its boundary.

## The files

