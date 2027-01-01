#!/usr/bin/env python3
"""Compare the streets that `zr traffic match` finds for line locations with
the ways that they were written for.

    openlr-match.py BUNDLE [oracle/corpora/openlr.utrecht.txt] [--zr zr] [--least 0.95]

Each line of the corpus has a code and its ways as WAY:METRES, in their order.
A code is matched rightly if at least nine tenths of the found length lie on
those ways, and the found length is right within a tenth or 25 metres."""
import argparse
import collections
import json
import pathlib
import subprocess
import sys
import tempfile

here = pathlib.Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("bundle")
parser.add_argument("corpus", nargs="?", default=here / "corpora" / "openlr.utrecht.txt", type=pathlib.Path)
parser.add_argument("--zr", default="zr")
parser.add_argument("--least", type=float, default=0.95)
parser.add_argument("--show", type=int, default=20, help="how many wrong ones to list")
options = parser.parse_args()

asked = []
for line in options.corpus.read_text().splitlines():
    if line and not line.startswith("#"):
        code, ways = line.split()
        asked.append((code, [tuple(map(int, part.split(":"))) for part in ways.split(",")]))
with tempfile.NamedTemporaryFile("w", suffix=".txt") as codes:
    codes.write("\n".join(code for code, _ in asked) + "\n")
    codes.flush()
    out = subprocess.run([options.zr, "traffic", "match", options.bundle, codes.name], check=True, stdout=subprocess.PIPE, text=True).stdout
found = [json.loads(line) for line in out.splitlines() if line.strip()]
if len(found) != len(asked):
    sys.exit(f"{len(found)} answers for {len(asked)} lines")

results = collections.Counter()
kinds = collections.Counter()
shown = 0
for (code, ways), answer in zip(asked, found):
    kind = "one way" if len(ways) == 1 else "several ways"
    kinds[kind] += 1
    length = sum(metres for _, metres in ways)
    if answer.get("failure"):
        result = answer["failure"]
    else:
        known = {way for way, _ in ways}
        total = sum(street["metres"] for street in answer["streets"])
        right = sum(street["metres"] for street in answer["streets"] if street["edge_key"]["way_id"] in known)
        fits = right >= 0.9 * total or total - right <= 5
        result = "right" if fits and abs(total - length) <= max(25, length / 10) else "wrong"
    results[kind, result] += 1
    if result != "right" and shown < options.show:
        shown += 1
        streets = " ".join(f"{s['edge_key']['way_id']}:{s['metres']:.0f}" for s in answer["streets"])
        print(f"{result}: {code} for {ways}, found {streets}")

right = 0
for kind, count in sorted(kinds.items()):
    own = results[kind, "right"]
    right += own
    others = ", ".join(f"{name} {n}" for (k, name), n in sorted(results.items()) if k == kind and name != "right")
    print(f"{kind}: {own} of {count} right ({own / count:.2%}); {others or 'nothing else'}")
print(f"all: {right} of {len(asked)} right ({right / len(asked):.2%})")
sys.exit(0 if right >= options.least * len(asked) else 1)
