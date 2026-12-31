import type { RouteRequest } from '../src/index.ts'
import { afterAll, beforeAll, describe, expect, test } from 'bun:test'
import { existsSync, readFileSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { suffix } from 'bun:ffi'
import { Router, RouterError } from '../src/index.ts'

// `zig build capi-fixture` makes both.
const root = resolve(import.meta.dir, '..', '..', '..')
const library = process.env.ZIG_ROUTING_LIBRARY ?? join(root, 'zig-out', 'lib', `libzig_routing.${suffix}`)
const fixture = join(root, 'zig-out', 'capi-fixture')
if (!existsSync(library) || !existsSync(fixture))
  throw new Error('Run `zig build lib capi-fixture` first')

const config = JSON.parse(readFileSync(join(fixture, 'config.json'), 'utf8'))
config.zig_routing.bundle_path = join(fixture, 'bundle')
const request: RouteRequest = JSON.parse(readFileSync(join(fixture, 'request.json'), 'utf8'))
const { locations } = request

let router: Router
beforeAll(() => {
  router = new Router({ config, library, workers: 2 })
})
afterAll(() => router.close())

describe('endpoints', () => {
  test('route', async () => {
    const { trip } = await router.route(request)
    expect(trip.legs).toHaveLength(1)
    expect(trip.summary.length).toBeGreaterThan(0)
    expect(trip.legs[0]!.maneuvers!.length).toBeGreaterThan(1)
    expect(router.callSync('route', request).trip.legs).toEqual(trip.legs)
  })

  test('route in other formats', async () => {
    const osrm = await router.route({ ...request, format: 'osrm' })
    expect(osrm.code).toBe('Ok')
    expect(osrm.routes).toHaveLength(1)
    expect(await router.route({ ...request, format: 'gpx' })).toStartWith('<?xml')
    const message = await router.route({ ...request, format: 'pbf' })
    expect(message).toBeInstanceOf(Uint8Array)
    expect(message.length).toBeGreaterThan(100)
  })

  test('optimized_route', async () => {
    expect((await router.optimizedRoute({ costing: 'auto', locations })).trip.legs).toHaveLength(1)
  })

  test('sources_to_targets', async () => {
    const matrix = { costing: 'auto', sources: locations, targets: locations } as const
    const { sources_to_targets: cells } = await router.matrix(matrix)
    expect(cells).toHaveLength(2)
    expect(cells[0]![1]!.time).toBeGreaterThan(0)
    const rows = await router.matrix({ ...matrix, verbose: false })
    expect(rows.sources_to_targets.durations[0]![1]).toBe(cells[0]![1]!.time)
  })

  test('isochrone', async () => {
    const area = await router.isochrone({ costing: 'pedestrian', locations: locations.slice(0, 1), contours: [{ time: 1 }], polygons: true })
    expect(area.features[0]!.geometry.type).toBe('Polygon')
    expect(area.features[0]!.properties.contour).toBe(1)
  })

  test('locate', async () => {
    const places = await router.locate({ costing: 'auto', locations })
    expect(places).toHaveLength(2)
    expect(places[0]!.edges![0]!.way_id).toBeGreaterThan(0)
  })

  test('trace_route and trace_attributes', async () => {
    const trace = { costing: 'auto', shape: locations.map(({ lat, lon }) => ({ lat, lon })), shape_match: 'map_snap' } as const
    expect((await router.traceRoute(trace)).trip.legs).toHaveLength(1)
    const { edges, matched_points: points } = await router.traceAttributes(trace)
    expect(edges!.length).toBeGreaterThan(0)
    expect(points![0]!.type).toBe('matched')
  })

  test('status, centroid and transit_available', async () => {
    expect((await router.status({})).version).toBeString()
    expect((await router.centroid({ costing: 'pedestrian', locations })).trip).toBeObject()
    expect((await router.transitAvailable({ locations }))[0]!.istransit).toBe(false)
  })

  test('expansion', async () => {
    const seen = await router.expansion({ action: 'isochrone', costing: 'auto', locations: locations.slice(0, 1), contours: [{ time: 1 }] })
    expect(seen.type).toBe('FeatureCollection')
  })

  test('tile and height say what they lack', async () => {
    const height = router.height({ shape: locations })
    await expect(height).rejects.toThrow(RouterError)
    const { status, body } = await router.send('tile', '{"tile":{"x":0,"y":0,"z":30}}')
    expect(status).toBe(400)
    expect(body).toBeString()
  })
})

describe('errors', () => {
  test('a refused request has its code', async () => {
    const error = await router.route({ costing: 'auto', locations: [] }).catch(error => error)
    expect(error).toBeInstanceOf(RouterError)
    expect(error.status).toBe(400)
    expect(error.code).toBeNumber()
    expect(error.message).not.toBeEmpty()
    expect(() => router.callSync('route', { costing: 'auto', locations: [] })).toThrow(RouterError)
  })

  test('bytes are a message', async () => {
    const { status } = await router.send('route', new Uint8Array([0xFF, 0xFF]))
    expect(status).toBe(400)
  })

  test('a graph that cannot be opened', () => {
    expect(() => new Router({ config: { zig_routing: { bundle_path: '/no/such/bundle' } }, library })).toThrow()
    expect(() => new Router({ config, library: '/no/such/library' })).toThrow('/no/such/library')
  })
})

describe('cancelling', () => {
  test('before the call, and while it waits or runs', async () => {
    const reason = new Error('no longer needed')
    await expect(router.route(request, { signal: AbortSignal.abort(reason) })).rejects.toBe(reason)
    const controllers = Array.from({ length: 40 }, () => new AbortController())
    const calls = controllers.map(({ signal }) => router.route(request, { signal }).then(() => 'answered', error => error))
    controllers.forEach((controller, i) => i % 2 === 0 && controller.abort(reason))
    const found = await Promise.all(calls)
    found.forEach((result, i) => expect(result).toBe(i % 2 === 0 ? reason : 'answered'))
    // Nothing of that reaches later requests.
    for (let i = 0; i < 20; i++)
      expect((await router.route(request)).trip.legs).toHaveLength(1)
  })

  test('closing gives up what is left', async () => {
    const other = new Router({ config, library, workers: 1 })
    const calls = Array.from({ length: 5 }, () => other.route(request).catch(error => error.message))
    await other.close()
    await other.close()
    expect(await Promise.all(calls)).toEqual(Array.from({ length: 5 }, () => 'The router is closed'))
    await expect(other.route(request)).rejects.toThrow('closed')
    expect(() => other.callSync('route', request)).toThrow('closed')
  })
})

test('many requests at once have the answers of one after the other', async () => {
  const wanted = router.sendSync('route', JSON.stringify(request)).body
  const answers = await Promise.all(Array.from({ length: 500 }, () => router.send('route', JSON.stringify(request))))
  for (const { status, body } of answers) {
    expect(status).toBe(200)
    expect(body).toBe(wanted)
  }
})

test('a program ends without closing the router', async () => {
  const script = `
    import { Router } from ${JSON.stringify(join(import.meta.dir, '..', 'src', 'index.ts'))}
    const router = new Router(${JSON.stringify({ config, library, workers: 1 })})
    console.log((await router.route(${JSON.stringify(request)})).trip.legs.length)
  `
  const child = Bun.spawn([process.execPath, '-e', script], { stdout: 'pipe', stderr: 'pipe', timeout: 20_000, killSignal: 'SIGKILL' })
  expect(await child.stdout.text()).toBe('1\n')
  expect(await child.exited).toBe(0)
})
