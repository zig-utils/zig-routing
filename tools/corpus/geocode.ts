#!/usr/bin/env bun
// The query corpora of `zr geocode eval` (issue P12.10).
//
//   bun tools/corpus/geocode.ts REGION=FILE.osm.pbf ... [--out DIR] [--check]
//
// Writes DIR/REGION.jsonl (default bench/geocode), with the places that the
// queries are for. --check compares with what is there instead.
//
// The queries are drawn from the names and addresses of the OSM file, the hard
// ones are written by hand in hard.ts. No one has typed them, so there is no
// personal data in them. A query is only taken if one place can be meant: a
// chain with two shops in a city or a prefix of two streets is left out.
//
// Output is a function of the files and this one. Every kind of query has its
// own stream of random numbers.

import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { hard } from './hard'
import { around, type Box, readOsm, type Thing } from './osm'

const ROOT = resolve(import.meta.dir, '../..')

interface Region {
  country: string
  /** Of a street and a house number. */
  address: (street: string, number: string) => string
  /** Of a postcode and a city. */
  town: (postcode: string, city: string) => string
}

const numberLast = (street: string, number: string) => `${street} ${number}`
const numberFirst = (street: string, number: string) => `${number} ${street}`
const postcodeFirst = (postcode: string, city: string) => `${postcode} ${city}`

const regions: Record<string, Region> = {
  liechtenstein: { country: 'LI', address: numberLast, town: postcodeFirst },
  luxembourg: { country: 'LU', address: numberFirst, town: postcodeFirst },
  bremen: { country: 'DE', address: numberLast, town: postcodeFirst },
  utrecht: { country: 'NL', address: numberLast, town: postcodeFirst },
  'district-of-columbia': { country: 'US', address: numberFirst, town: (postcode, city) => `${city}, DC ${postcode}` },
}

const counts = { address: 280, street: 240, place: 100, poi: 220, postcode: 60, misspelt: 180, partial: 140 }
type Kind = keyof typeof counts

export interface Case {
  q: string
  kind: Kind | 'hard'
  osm?: string[]
  name?: string
  street?: string
  number?: string
  postcode?: string
  box: Box
  within: number
}

/** A place that queries can be made for. */
interface Target {
  name: string
  city: string
  things: Thing[]
  box: Box
}

/** sfc32 seeded through splitmix32 from FNV-1a of the name. */
function rng(name: string): () => number {
  let h = 0x811C9DC5
  for (const c of name) h = Math.imul(h ^ c.charCodeAt(0), 0x01000193) >>> 0
  const split = () => {
    h = (h + 0x9E3779B9) >>> 0
    let z = h
    z = Math.imul(z ^ (z >>> 16), 0x85EBCA6B)
    z = Math.imul(z ^ (z >>> 13), 0xC2B2AE35)
    return (z ^ (z >>> 16)) >>> 0
  }
  let [a, b, c, d] = [split(), split(), split(), 1]
  const next = () => {
    const t = (((a + b) >>> 0) + d) >>> 0
    d = (d + 1) >>> 0
    a = b ^ (b >>> 9)
    b = (c + (c << 3)) >>> 0
    c = ((c << 21) | (c >>> 11)) >>> 0
    c = (c + t) >>> 0
    return t / 4294967296
  }
  for (let i = 0; i < 12; i++) next()
  return next
}

/** Metres along both sides of a box. Good enough for the size of a city. */
function extent(box: Box): number {
  return Math.max((box[3] - box[1]) * 111_195, (box[2] - box[0]) * 111_195 * Math.cos((box[1] + box[3]) / 2 * Math.PI / 180))
}

const corners = (box: Box): Array<[number, number]> => [[box[0], box[1]], [box[2], box[3]]]
const middle = (box: Box): [number, number] => [(box[0] + box[2]) / 2, (box[1] + box[3]) / 2]
/** Metres between two boxes. */
function gap(one: Box, other: Box): number {
  const up = Math.max(0, one[1] - other[3], other[1] - one[3]) * 111_195
  const right = Math.max(0, one[0] - other[2], other[0] - one[2]) * 111_195 * Math.cos(one[1] * Math.PI / 180)
  return Math.hypot(up, right)
}
const unite = (things: Thing[]): Box => around(things.flatMap(one => corners(one.box)))!

function grouped<T>(list: T[], key: (one: T) => string | undefined): Map<string, T[]> {
  const groups = new Map<string, T[]>()
  for (const one of list) {
    const name = key(one)
    if (name === undefined)
      continue
    const group = groups.get(name)
    if (group)
      group.push(one)
    else groups.set(name, [one])
  }
  return groups
}

const poiKeys = ['amenity', 'shop', 'tourism', 'leisure', 'historic', 'healthcare', 'office', 'railway', 'aeroway']
const placeKinds = ['city', 'town', 'village', 'suburb', 'quarter', 'hamlet', 'neighbourhood']
const roads = new Set(['motorway', 'trunk', 'primary', 'secondary', 'tertiary', 'unclassified', 'residential', 'living_street', 'pedestrian', 'service', 'road', 'track', 'footway', 'path', 'cycleway', 'steps'])

const isPoi = (one: Thing) => poiKeys.some(key => one.tags[key] !== undefined && one.tags[key] !== 'no')
// Written as in the file, on one line and without a list of names.
const isPlain = (name: string | undefined): name is string => name !== undefined && name.length > 2 && !/[;\n"\\]/.test(name)

/** Finds the closest address, so that streets and shops have a city. */
class Nearby {
  cells = new Map<string, Thing[]>()
  constructor(list: Thing[]) {
    for (const one of list) {
      const key = this.key(...middle(one.box))
      const cell = this.cells.get(key)
      if (cell)
        cell.push(one)
      else this.cells.set(key, [one])
    }
  }

  key(lon: number, lat: number, right = 0, up = 0): string {
    return `${Math.floor(lon * 200) + right},${Math.floor(lat * 200) + up}`
  }

  closest(point: [number, number], most: number, fits: (one: Thing) => boolean = () => true): Thing | undefined {
    let best: Thing | undefined
    let metres = most
    for (let right = -1; right <= 1; right++) {
      for (let up = -1; up <= 1; up++) {
        for (const one of this.cells.get(this.key(...point, right, up)) ?? []) {
          if (!fits(one))
            continue
          const other = middle(one.box)
          const width = (other[0] - point[0]) * 111_195 * Math.cos(point[1] * Math.PI / 180)
          const away = Math.sqrt(width ** 2 + ((other[1] - point[1]) * 111_195) ** 2)
          if (away < metres) {
            metres = away
            best = one
          }
        }
      }
    }
    return best
  }
}

function build(name: string, path: string): Case[] {
  const region = regions[name]
  if (!region)
    throw new Error(`there is no region ${name}`)
  const things = readOsm(path, tags => tags.name !== undefined || tags['addr:housenumber'] !== undefined)

  const addresses = things.filter(({ tags }) => isPlain(tags['addr:street']) && /^\d+[a-z]?$/i.test(tags['addr:housenumber'] ?? '') && isPlain(tags['addr:city']) && isPlain(tags['addr:postcode']))
  const nearby = new Nearby(addresses)
  const cityOf = (one: Thing, street?: string) =>
    one.tags['addr:city'] ?? nearby.closest(middle(one.box), 400, other => street === undefined || other.tags['addr:street'] === street)?.tags['addr:city']

  // A place and its city, unless two of them are far apart.
  const collect = (list: Thing[], city: (one: Thing) => string | undefined, most: number): Target[] =>
    [...grouped(list, (one) => {
      const town = city(one)
      return isPlain(town) ? `${one.tags.name}\n${town}` : undefined
    }).values()].map(group => ({ name: group[0].tags.name, city: city(group[0])!, things: group, box: unite(group) })).filter(({ box }) => extent(box) < most)

  const ways = things.filter(one => one.id[0] === 'W' && roads.has(one.tags.highway) && isPlain(one.tags.name))
  const strays = grouped(ways.filter(one => !isPlain(cityOf(one, one.tags.name))), one => one.tags.name)
  const streets = collect(ways, one => cityOf(one, one.tags.name), Infinity).map((street) => {
    // The parts of a street without a house next to them belong to it too.
    let rest = strays.get(street.name) ?? []
    let near = rest
    while (near.length > 0) {
      near = rest.filter(one => street.things.some(other => gap(one.box, other.box) < 150))
      rest = rest.filter(one => !near.includes(one))
      street.things.push(...near)
    }
    return { ...street, box: unite(street.things) }
  }).filter(({ box }) => extent(box) < 5000)
  const named = things.filter(one => isPlain(one.tags.name))
  const pois = collect(named.filter(one => isPoi(one) && one.tags.highway === undefined), one => cityOf(one), 300)
  const places = [...grouped(named.filter(one => one.id[0] === 'N' && placeKinds.includes(one.tags.place)), one => one.tags.name).values()]
    .filter(group => group.length === 1)
    .map(([one]) => ({ name: one.tags.name, city: '', things: [one], box: one.box }))
  // The bigger ones first, as far as there are enough.
  const settlements = placeKinds.flatMap(kind => places.filter(({ things: [one] }) => one.tags.place === kind))

  const cases: Case[] = []
  const asked = new Set<string>()
  function draw<T>(kind: Kind, list: T[], make: (one: T, random: () => number) => Case | undefined): void {
    const random = rng(`${name}:${kind}`)
    const rest = [...list]
    let taken = 0
    while (rest.length > 0 && taken < counts[kind]) {
      const pick = Math.floor(random() * rest.length)
      const one = rest[pick]
      rest[pick] = rest[rest.length - 1]
      rest.pop()
      const made = make(one, random)
      if (!made || asked.has(made.q))
        continue
      asked.add(made.q)
      cases.push(made)
      taken++
    }
  }
  const osm = (target: { things: Thing[] }) => target.things.map(one => one.id).sort()
  const answer = (kind: Kind, target: Target, within: number, q: string): Case => ({ q, kind, osm: osm(target), name: target.name, box: target.box, within })

  // Addresses, half of them without the postcode.
  const houses = [...grouped(addresses, ({ tags }) => `${tags['addr:street']}\n${tags['addr:housenumber'].toLowerCase()}\n${tags['addr:city']}`).values()]
    .map(group => ({ things: group, box: unite(group) }))
    .filter(({ box }) => extent(box) < 150)
  draw('address', houses, ({ things: group, box }, random) => {
    const { tags } = group[0]
    const house = region.address(tags['addr:street'], tags['addr:housenumber'])
    const town = random() < 0.5 ? region.town(tags['addr:postcode'], tags['addr:city']) : tags['addr:city']
    const q = `${house}${random() < 0.7 ? ', ' : ' '}${town}`
    return { q: random() < 0.3 ? q.toLowerCase() : q, kind: 'address', osm: osm({ things: group }), street: tags['addr:street'], number: tags['addr:housenumber'], box, within: 100 }
  })

  const withCity = (target: Target, random: () => number) => `${target.name}${random() < 0.5 ? ', ' : ' '}${target.city}`
  draw('street', streets, (target, random) => answer('street', target, 100, random() < 0.3 ? withCity(target, random).toLowerCase() : withCity(target, random)))
  draw('place', settlements.slice(0, counts.place * 2), target => answer('place', target, 3000, target.name))
  draw('poi', pois, (target, random) => answer('poi', target, 100, withCity(target, random)))

  const areas = [...grouped(addresses, ({ tags }) => tags['addr:postcode']).entries()]
    .map(([postcode, group]) => ({ postcode, city: group[0].tags['addr:city'], one: grouped(group, ({ tags }) => tags['addr:city']).size === 1, box: unite(group) }))
    .filter(({ box }) => extent(box) < 20_000)
  draw('postcode', areas, ({ postcode, city, one, box }, random) => ({ q: one && random() < 0.5 ? region.town(postcode, city) : postcode, kind: 'postcode', postcode, box, within: 500 }))

  // One mistake in a word of the name.
  draw('misspelt', [...streets, ...pois, ...places], (target, random) => {
    const words = [...target.name.matchAll(/\p{L}{6,}/gu)]
    if (words.length === 0)
      return undefined
    const word = words[Math.floor(random() * words.length)]
    // The first letter is hardly ever wrong.
    const at = word.index + 1 + Math.floor(random() * (word[0].length - 2))
    const [a, b] = [target.name[at], target.name[at + 1]]
    const mistake = Math.floor(random() * 4)
    if (mistake === 0 && a === b)
      return undefined
    const wrong = [b + a, b, a + a + b, String.fromCharCode(97 + Math.floor(random() * 26)) + b][mistake]
    const text = target.name.slice(0, at) + wrong + target.name.slice(at + 2)
    if (text === target.name || places.some(other => other.name === text))
      return undefined
    return answer('misspelt', target, target.city ? 100 : 3000, target.city ? `${text}, ${target.city}` : text)
  })

  // What someone has typed so far. Nothing else begins like it.
  const all = [...new Set([...streets, ...pois, ...places].map(target => target.name.toLowerCase()))].sort()
  const begins = (text: string) => {
    let low = 0
    let high = all.length
    while (low < high) {
      const half = (low + high) >>> 1
      if (all[half] < text)
        low = half + 1
      else high = half
    }
    let found = 0
    while (all[low + found]?.startsWith(text) && found < 2) found++
    return found
  }
  const once = grouped([...streets, ...places], target => target.name.toLowerCase())
  draw('partial', [...streets, ...places].filter(target => once.get(target.name.toLowerCase())!.length === 1), (target, random) => {
    const text = target.name.slice(0, Math.max(4, Math.ceil(target.name.length * (0.6 + 0.3 * random())))).trimEnd()
    if (text.length >= target.name.length || begins(text.toLowerCase()) !== 1)
      return undefined
    return answer('partial', target, target.city ? 100 : 3000, text)
  })

  const missing = new Set<string>()
  for (const [q, meant, kind] of hard[name] ?? []) {
    const of = { street: streets, poi: [...pois, ...collect(named.filter(isPoi), () => 'any', 1000)], place: places }[kind]
    const target = of.find(one => one.name === meant)
    if (!target) {
      const word = meant.split(/\P{L}+/u).sort((a, b) => b.length - a.length)[0]
      const near = new Set(named.filter(one => one.tags.name.includes(word)).slice(0, 12).map(one => `"${one.tags.name}" (${one.id})`))
      missing.add(`no ${kind} "${meant}", but ${[...near].join(', ') || 'nothing like it'}`)
      continue
    }
    cases.push({ ...answer('place', target, kind === 'place' ? 3000 : 200, q), kind: 'hard' })
  }
  if (missing.size !== 0)
    throw new Error(`${name}:\n${[...missing].join('\n')}`)
  return cases
}

const round = (box: Box) => box.map(value => Math.round(value * 1e5) / 1e5)

const argv = process.argv.slice(2)
const outAt = argv.indexOf('--out')
const out = resolve(ROOT, outAt >= 0 ? argv[outAt + 1] : 'bench/geocode')
const check = argv.includes('--check')
const inputs = argv.filter(arg => /^[a-z-]+=/.test(arg)).map(arg => [arg.slice(0, arg.indexOf('=')), arg.slice(arg.indexOf('=') + 1)])
if (inputs.length === 0)
  throw new Error('give at least one REGION=FILE')
mkdirSync(out, { recursive: true })
let differs = false
let failed = false
for (const [name, path] of inputs) {
  let cases: Case[]
  try {
    cases = build(name, path)
  }
  catch (error) {
    console.error(String(error))
    failed = true
    continue
  }
  const text = cases.map(one => `${JSON.stringify({ ...one, box: round(one.box) })}\n`).join('')
  const file = join(out, `${name}.jsonl`)
  const kinds = [...grouped(cases, one => one.kind)].map(([kind, list]) => `${kind} ${list.length}`).join(', ')
  if (check) {
    const same = existsSync(file) && readFileSync(file, 'utf8') === text
    differs ||= !same
    console.log(`${name}: ${same ? 'as checked in' : 'DIFFERS'} (${kinds})`)
  }
  else {
    writeFileSync(file, text)
    console.log(`${name}: ${cases.length} queries (${kinds})`)
  }
}
if (failed || differs)
  process.exit(1)
