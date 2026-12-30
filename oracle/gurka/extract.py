#!/usr/bin/env python3
"""Read the maps and requests out of Valhalla's gurka tests.

    extract.py VALHALLA/test/gurka OUT.json

A gurka test draws a small map as text, gives tags to its ways and nodes, and
asks for routes on it. This follows the C++ from top to bottom and keeps the
variables that hold drawings, ways, nodes and relations. Every `buildtiles`
becomes a map, and every `do_action` a request to the map it names. What needs
more than literals and such variables is counted and left out.
"""

import collections
import glob
import json
import math
import os
import re
import sys

TOKEN = re.compile(
    r'(?P<space>\s+|//[^\n]*|/\*.*?\*/|\#[^\n]*)'
    r'|(?P<raw>R"(?P<tag>\w*)\((?P<body>.*?)\)(?P=tag)")'
    r'|(?P<text>"(?:[^"\\\n]|\\.)*")'
    r"|(?P<char>'(?:[^'\\]|\\.)*')"
    r'|(?P<number>\d+(?:\.\d+)?(?:[eE][-+]?\d+)?[fFlLuU]*|\.\d+f?)'
    r'|(?P<name>[A-Za-z_]\w*(?:\s*::\s*[A-Za-z_]\w*)*)'
    r'|(?P<mark>->|<<|>>|==|!=|&&|\|\||\+\+|--|[-+*/%&|<>=!?:;,.(){}\[\]~^])',
    re.S,
)
EARTH = 6378160.187  # midgard::kRadEarthMeters


class Unknown(Exception):
    pass


def tokens(text):
    out, at = [], 0
    while at < len(text):
        m = TOKEN.match(text, at)
        if not m:
            at += 1
            continue
        at = m.end()
        kind = m.lastgroup if m.lastgroup not in ("tag", "body") else "raw"
        if m.group("space") is not None:
            continue
        if m.group("raw") is not None:
            out.append(("text", m.group("body")))
        elif m.group("text") is not None:
            out.append(("text", json.loads(m.group("text").replace("\\'", "'").replace("\\x", "\\u00"))))
        elif m.group("name") is not None:
            out.append(("name", re.sub(r"\s+", "", m.group("name"))))
        elif m.group("number") is not None:
            out.append(("number", float(m.group("number").rstrip("fFlLuU"))))
        else:
            out.append((kind, m.group(0)))
    return out


def last(name):
    return name.split("::")[-1]


class Reader:
    """Values of the C++ expressions that start at a token."""

    def __init__(self, code, known):
        self.code, self.known = code, known

    def mark(self, at, what):
        return at < len(self.code) and self.code[at] == ("mark", what)

    def value(self, at):
        left, at = self.term(at)
        while at < len(self.code) and self.code[at][0] == "mark" and self.code[at][1] in "+-*/":
            sign = self.code[at][1]
            right, at = self.term(at + 1)
            if isinstance(left, str) and isinstance(right, str) and sign == "+":
                left += right
            elif isinstance(left, float) and isinstance(right, float):
                left = {"+": left + right, "-": left - right, "*": left * right, "/": left / right if right else 0.0}[sign]
            else:
                raise Unknown("sum")
        return left, at

    def term(self, at):
        if at >= len(self.code):
            raise Unknown("end")
        kind, what = self.code[at]
        if kind == "text":
            while at + 1 < len(self.code) and self.code[at + 1][0] == "text":
                at += 1
                what += self.code[at][1]
            return what, at + 1
        if kind == "number":
            return what, at + 1
        if (kind, what) == ("mark", "-"):
            found, at = self.term(at + 1)
            if not isinstance(found, float):
                raise Unknown("minus")
            return -found, at
        if (kind, what) == ("mark", "{"):
            return self.items(at + 1, "}")
        if (kind, what) == ("mark", "("):
            found, at = self.value(at + 1)
            if not self.mark(at, ")"):
                raise Unknown("bracket")
            return found, at + 1
        if kind != "name":
            raise Unknown(what)
        name = last(what)
        if name in ("true", "false"):
            return name, at + 1
        if name in ("way_member", "node_member", "relation_member"):
            return name, at + 1
        if self.mark(at + 1, "(") or self.mark(at + 1, "{"):
            found, after = self.items(at + 2, ")" if self.mark(at + 1, "(") else "}")
            if name in ("string", "PointLL", "ways", "nodes", "relations", "relation", "vector", "to_string", "nodelayout"):
                if name in ("string",) and len(found) == 1:
                    return found[0], after
                if name == "to_string":
                    return ("%d" % found[0] if found[0] == int(found[0]) else "%f" % found[0]), after
                return found, after
            if name == "map_to_coordinates":
                return layout(*found[:3]), after
            raise Unknown(name)
        if name in self.known:
            return self.known[name], at + 1
        if what.startswith(("valhalla::Options::", "Options::")):
            return name, at + 1
        raise Unknown(name)

    def items(self, at, end):
        out, first = [], at
        while not self.mark(at, end):
            try:
                found, after = self.value(at)
                if not (self.mark(after, ",") or self.mark(after, end)):
                    raise Unknown("list")
                out.append(found)
            except Unknown:
                # A tag whose value is a parameter of the test is left out.
                pair = end == "}" and len(out) == 1 and isinstance(out[0], str) and at == first + 2
                after = self.skip(at)
                if not pair or not self.mark(after, end):
                    raise
            at = after + 1 if self.mark(after, ",") else after
        return out, at + 1

    def skip(self, at):
        """The comma or bracket that ends the expression at a token."""
        depth = 0
        while at < len(self.code):
            kind, what = self.code[at]
            if kind == "mark":
                if what in ("(", "{", "["):
                    depth += 1
                elif what in (")", "}", "]"):
                    if depth == 0:
                        break
                    depth -= 1
                elif what == "," and depth == 0:
                    break
            at += 1
        return at

    def arguments(self, at):
        """The arguments of a call as far as they can be read, None for others."""
        out = []
        while not self.mark(at, ")"):
            try:
                found, after = self.value(at)
                if not (self.mark(after, ",") or self.mark(after, ")")):
                    raise Unknown("argument")
            except Unknown:
                found, after = None, self.skip(at)
            out.append((found, self.code[at:after]))
            at = after + 1 if self.mark(after, ",") else after
            if at >= len(self.code):
                break
        return out, at + 1


def layout(drawing, grid, corner=None):
    """map_to_coordinates of gurka.cc."""
    if not isinstance(drawing, str) or not isinstance(grid, float):
        raise Unknown("layout")
    west, north = corner if corner else (0.0, 0.0)
    lines = [line for line in drawing.split("\n")]
    while lines and not lines[0].strip():
        lines.pop(0)
    margin = min((len(line) - len(line.lstrip()) for line in lines if line.strip()), default=0)
    places = {}
    for y, line in enumerate(lines):
        line = line[margin:] if len(line) >= margin else line
        for x, mark in enumerate(line):
            if mark.isascii() and mark.isalnum():
                lon = west + math.degrees(x * grid / EARTH)
                lat = north - math.degrees(2 * math.atan(math.exp(y * grid / EARTH)) - math.pi / 2)
                places[mark] = [lon, lat]
    return places


def table(found):
    """A C++ map: the first of two equal keys stays."""
    out = {}
    if isinstance(found, dict):
        return dict(found)
    for entry in found or []:
        if isinstance(entry, list) and len(entry) == 1:
            continue
        if not (isinstance(entry, list) and len(entry) == 2 and isinstance(entry[0], str)):
            raise Unknown("table")
        out.setdefault(entry[0], entry[1])
    return out


def tagged(found):
    return {name: {k: str(v) for k, v in table(tags).items()} for name, tags in table(found).items()}


def relations(found):
    out = []
    for relation in found or []:
        members, tags = (relation + [[]])[:2]
        for member in members:
            if len(member) not in (2, 3) or not all(isinstance(part, str) for part in member):
                raise Unknown("member")
        out.append({"members": [[m[0], m[1], m[2] if len(m) == 3 else ""] for m in members], "tags": table(tags)})
    return out


def read(path, missed):
    code = tokens(open(path, encoding="utf-8").read())
    known, built, maps = {}, {}, []
    reader = Reader(code, known)
    for at, (kind, what) in enumerate(code):
        if kind != "name":
            continue
        name = last(what)
        # `ways["AB"]["maxspeed"] = "50"` changes a table that is known.
        if reader.mark(at + 1, "[") and isinstance(known.get(name), (list, dict)) and at + 3 < len(code) and code[at + 2][0] == "text":
            keys, to = [], at + 1
            while reader.mark(to, "[") and code[to + 1][0] == "text":
                keys.append(code[to + 1][1])
                to += 3
            if reader.mark(to, "="):
                try:
                    found, _ = reader.value(to + 1)
                    inner = known[name] = table(known[name])
                    for key in keys[:-1]:
                        inner[key] = table(inner.get(key, {}))
                        inner = inner[key]
                    inner[keys[-1]] = found
                except Unknown:
                    known.pop(name, None)
            continue
        if reader.mark(at + 1, ";") and at and code[at - 1][0] == "name" and last(code[at - 1][1]) in ("ways", "nodes", "relations"):
            known[name] = []
        # `Test::map = {}` only defines what the test fills in.
        elif "::" in what and [t[1] for t in code[at + 1 : at + 5]] == ["=", "{", "}", ";"]:
            continue
        elif reader.mark(at + 1, "=") or (reader.mark(at + 1, "{") and at and code[at - 1][0] == "name"):
            to = at + 2 if reader.mark(at + 1, "=") else at + 1
            try:
                known[name] = reader.value(to)[0]
            except (Unknown, TypeError, IndexError):
                known.pop(name, None)
        if name in ("buildtiles", "build_pbf") and reader.mark(at + 1, "("):
            back = at - 1
            target = last(code[back - 1][1]) if reader.mark(back, "=") and code[back - 1][0] == "name" else ""
            given, _ = reader.arguments(at + 2)
            values = [value for value, _ in given]
            try:
                if len(values) < 4 or not isinstance(values[0], dict) or None in values[1:4]:
                    raise Unknown("map")
                options = {}
                for value in values[5:]:
                    if isinstance(value, list) and all(isinstance(pair, list) and len(pair) == 2 for pair in value):
                        options.update(table(value))
                found = {
                    "suite": os.path.basename(path)[5:-3],
                    "number": len(maps),
                    "places": values[0],
                    "ways": tagged(values[1]),
                    "nodes": tagged(values[2]),
                    "relations": relations(values[3]),
                    # Paths are those of the test's folder.
                    "options": {k: v for k, v in options.items() if isinstance(v, (str, float)) and "/" not in str(v)},
                    "requests": [],
                }
                if not found["ways"]:
                    raise Unknown("no ways")
                maps.append(found)
                built[target] = found
            except (Unknown, TypeError, AttributeError):
                missed["maps"] += 1
                built.pop(target, None)
        if name == "do_action" and reader.mark(at + 1, "("):
            given, _ = reader.arguments(at + 2)
            values = [value for value, _ in given]
            holder = given[1][1] if len(given) > 1 else []
            target = last(holder[-1][1]) if holder and holder[-1][0] == "name" else None
            found = built.get(target)
            action = values[0] if values else None
            if found is None or not isinstance(action, str) or len(values) < 3:
                missed["requests"] += 1
                continue
            try:
                places = found["places"]
                point = lambda label: {"lon": places[label][0], "lat": places[label][1]}
                if isinstance(values[2], str):
                    body = json.loads(values[2])
                elif isinstance(values[2], list):
                    costing, options, kind_of_stop = values[3], values[4] if len(values) > 4 else [], values[7] if len(values) > 7 and values[7] else "break"
                    if not isinstance(costing, str):
                        raise Unknown("costing")
                    more = action == "sources_to_targets" and isinstance(values[3], list)
                    if more:
                        raise Unknown("matrix")
                    stops = [point(label) for label in values[2]]
                    if action == "trace_route" or action == "trace_attributes":
                        body = {"shape": stops, "shape_match": "map_snap"}
                    else:
                        body = {"locations": [dict(stop, type=kind_of_stop) for stop in stops]}
                    body["costing"] = costing
                    body["costing_options"] = {costing: {}}
                    for key, value in table(options or []).items():
                        put(body, key, value if isinstance(value, str) else str(value))
                else:
                    raise Unknown("places")
                found["requests"].append([action, body])
            except (Unknown, KeyError, ValueError, TypeError, IndexError):
                missed["requests"] += 1
    return maps


def put(body, pointer, value):
    parts = pointer.strip("/").split("/")
    for part, following in zip(parts, parts[1:]):
        fresh = [] if following == "-" or following.isdigit() else {}
        if isinstance(body, list):
            if part == "-" or int(part) >= len(body):
                body.append(fresh)
                part = len(body) - 1
            body = body[int(part)]
        else:
            body = body.setdefault(part, fresh)
    if isinstance(body, list):
        body.append(value)
    else:
        body[parts[-1]] = value


def main():
    missed, maps = collections.Counter(), []
    for path in sorted(glob.glob(os.path.join(sys.argv[1], "test_*.cc"))):
        maps += read(path, missed)
    json.dump(maps, open(sys.argv[2], "w"), indent=0)
    print(f"{len(maps)} maps of {len({m['suite'] for m in maps})} suites with {sum(len(m['requests']) for m in maps)} requests, not read: {dict(missed)}")


if __name__ == "__main__":
    main()
