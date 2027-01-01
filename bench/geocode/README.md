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

The queries and the places in them are from OpenStreetMap, © OpenStreetMap
contributors, [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/).

| File | Queries | Drawn from | SHA-256 |
| --- | ---: | --- | --- |
| `liechtenstein.jsonl` | 719 | `oracle/fetch.sh liechtenstein` | `b8b6c7f2122bd46a65b1d1c669b47c20df4f784a501ace3221d5ea6053121ecc` |
| `luxembourg.jsonl` | 1,243 | [luxembourg-260101](https://download.geofabrik.de/europe/luxembourg-260101.osm.pbf) | `d8f3e1dabb4d9d5489500c35432eb393089c32222cfff8cf50706852f0696a80` |
| `bremen.jsonl` | 1,232 | [bremen-260101](https://download.geofabrik.de/europe/germany/bremen-260101.osm.pbf) | `f53e7d31150ddb34a6464282ec58422c1dd8f16a7f69f7dee060d44a8fac9b51` |
| `utrecht.jsonl` | 1,150 | `oracle/fetch.sh utrecht` | `8522f893d9c9c201d19d8fc0e39a038ad25fb21f6832370d4d257b4b495b9fa7` |
| `district-of-columbia.jsonl` | 1,237 | [district-of-columbia-260101](https://download.geofabrik.de/north-america/us/district-of-columbia-260101.osm.pbf) | `c8200bada47aa9387ba45e2207201064cedf529b30cc1465dd2b811d3730954e` |

CI builds the first two and asks their queries. `bench/budgets/geocode.json` has
the least share of right answers for each.
