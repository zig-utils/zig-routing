// Reads the objects of an OSM PBF file. It shares no code with the importer of
// the router, so that a corpus made with it can tell on the importer.

import { readFileSync } from 'node:fs'
import { inflateSync } from 'node:zlib'

export type Tags = Record<string, string>
export type Box = [west: number, south: number, east: number, north: number]

export interface Thing {
  /** The type and the ID, like "W12". */
  id: string
  tags: Tags
  box: Box
}

class Fields {
  at = 0
  constructor(readonly bytes: Uint8Array) {}

  get done(): boolean {
    return this.at >= this.bytes.length
  }

  varint(): number {
    let value = 0
    let scale = 1
    while (true) {
      const byte = this.bytes[this.at++]
      if (byte === undefined)
        throw new Error('truncated varint')
      value += (byte & 127) * scale
      if (byte < 128)
        return value
      scale *= 128
    }
  }

  /** A signed number in zigzag order. */
  signed(): number {
    const value = this.varint()
    return value % 2 === 0 ? value / 2 : -(value + 1) / 2
  }

  slice(): Uint8Array {
    const length = this.varint()
    this.at += length
    if (this.at > this.bytes.length)
      throw new Error('truncated field')
    return this.bytes.subarray(this.at - length, this.at)
  }

  /** Calls back with each field: its number, and its bytes or its value. */
  each(use: (field: number, bytes: Uint8Array, value: number) => void): void {
    const none = new Uint8Array()
    while (!this.done) {
      const tag = this.varint()
      const wire = tag % 8
      if (wire === 0)
        use(Math.floor(tag / 8), none, this.varint())
      else if (wire === 2)
        use(Math.floor(tag / 8), this.slice(), 0)
      else
        throw new Error(`unexpected wire type ${wire}`)
    }
  }
}

function numbers(bytes: Uint8Array): number[] {
  const fields = new Fields(bytes)
  const list: number[] = []
  while (!fields.done) list.push(fields.varint())
  return list
}

function deltas(bytes: Uint8Array): number[] {
  const fields = new Fields(bytes)
  const list: number[] = []
  let last = 0
  while (!fields.done) list.push(last += fields.signed())
  return list
}

function* blocks(path: string): Generator<Uint8Array> {
  const file = readFileSync(path)
  let at = 0
  while (at < file.length) {
    const length = file.readUInt32BE(at)
    let type = ''
    let size = 0
    new Fields(file.subarray(at + 4, at + 4 + length)).each((field, bytes, value) => {
      if (field === 1)
        type = Buffer.from(bytes).toString()
      if (field === 3)
        size = value
    })
    at += 4 + length
    let content: Uint8Array | undefined
    new Fields(file.subarray(at, at + size)).each((field, bytes) => {
      if (field === 1)
        content = bytes
      if (field === 3)
        content = inflateSync(bytes)
    })
    at += size
    if (type !== 'OSMData')
      continue
    if (!content)
      throw new Error('unsupported compression')
    yield content
  }
}

/** Where the nodes are, by their ID. The file has them in order. */
class Places {
  ids = new Float64Array(1 << 20)
  points = new Float64Array(2 << 20)
  count = 0

  add(id: number, lon: number, lat: number): void {
    if (this.count > 0 && id <= this.ids[this.count - 1])
      throw new Error('the nodes are not sorted')
    if (this.count === this.ids.length) {
      const ids = new Float64Array(this.count * 2)
      const points = new Float64Array(this.count * 4)
      ids.set(this.ids)
      points.set(this.points)
      this.ids = ids
      this.points = points
    }
    this.ids[this.count] = id
    this.points[this.count * 2] = lon
    this.points[this.count * 2 + 1] = lat
    this.count++
  }

  find(id: number): [number, number] | undefined {
    let low = 0
    let high = this.count
    while (low < high) {
      const middle = (low + high) >>> 1
      if (this.ids[middle] < id)
        low = middle + 1
      else high = middle
    }
    return low < this.count && this.ids[low] === id ? [this.points[low * 2], this.points[low * 2 + 1]] : undefined
  }
}

export function around(points: Iterable<[number, number]>): Box | undefined {
  let box: Box | undefined
  for (const [lon, lat] of points) {
    box = box
      ? [Math.min(box[0], lon), Math.min(box[1], lat), Math.max(box[2], lon), Math.max(box[3], lat)]
      : [lon, lat, lon, lat]
  }
  return box
}

/** All nodes and ways that `wanted` accepts, in the order of the file. */
export function readOsm(path: string, wanted: (tags: Tags) => boolean): Thing[] {
  const things: Thing[] = []
  const places = new Places()
  const decoder = new TextDecoder()
  for (const block of blocks(path)) {
    const texts: string[] = []
    const groups: Uint8Array[] = []
    let granularity = 100
    let latOffset = 0
    let lonOffset = 0
    new Fields(block).each((field, bytes, value) => {
      if (field === 1)
        new Fields(bytes).each((_, text) => texts.push(decoder.decode(text)))
      if (field === 2)
        groups.push(bytes)
      if (field === 17)
        granularity = value
      if (field === 19)
        latOffset = value
      if (field === 20)
        lonOffset = value
    })
    const degrees = (value: number, offset: number) => Math.round((offset + granularity * value) / 100) / 1e7
    const keep = (id: string, tags: Tags, box: () => Box | undefined) => {
      if (!wanted(tags))
        return
      const area = box()
      if (area)
        things.push({ id, tags, box: area })
    }
    for (const group of groups) {
      new Fields(group).each((field, bytes) => {
        if (field === 1)
          throw new Error('nodes that are not dense')
        if (field === 2) {
          let ids: number[] = []
          let lats: number[] = []
          let lons: number[] = []
          let pairs: number[] = []
          new Fields(bytes).each((part, list) => {
            if (part === 1)
              ids = deltas(list)
            if (part === 8)
              lats = deltas(list)
            if (part === 9)
              lons = deltas(list)
            if (part === 10)
              pairs = numbers(list)
          })
          let next = 0
          for (let i = 0; i < ids.length; i++) {
            const lon = degrees(lons[i], lonOffset)
            const lat = degrees(lats[i], latOffset)
            places.add(ids[i], lon, lat)
            if (pairs[next] === 0 || pairs.length === 0) {
              next++
              continue
            }
            const tags: Tags = {}
            while (pairs[next] !== 0) {
              tags[texts[pairs[next]]] = texts[pairs[next + 1]]
              next += 2
            }
            next++
            keep(`N${ids[i]}`, tags, () => [lon, lat, lon, lat])
          }
        }
        if (field === 3) {
          let id = 0
          let keys: number[] = []
          let values: number[] = []
          let nodes: Uint8Array | undefined
          new Fields(bytes).each((part, list, value) => {
            if (part === 1)
              id = value
            if (part === 2)
              keys = numbers(list)
            if (part === 3)
              values = numbers(list)
            if (part === 8)
              nodes = list
          })
          if (keys.length === 0 || !nodes)
            return
          const tags: Tags = {}
          keys.forEach((key, i) => tags[texts[key]] = texts[values[i]])
          keep(`W${id}`, tags, () => around(deltas(nodes!).map(node => places.find(node)).filter(point => point !== undefined)))
        }
      })
    }
  }
  return things
}
