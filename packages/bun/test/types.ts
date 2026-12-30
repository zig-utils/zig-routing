// Checked by `tsc`, never run.
import type { Action, AnswerOf, CompactMatrixResponse, Endpoints, ExpansionResponse, HeightResponse, IsochroneResponse, LocateResponse, MatrixResponse, OsrmResponse, Router, RouteResponse, StatusResponse, TraceAttributesResponse, TransitAvailableResponse } from '../src/index.ts'

type Equal<A, B> = (<T>() => T extends A ? 1 : 2) extends (<T>() => T extends B ? 1 : 2) ? true : false
function same<A, B>(_: Equal<A, B>): void {}

declare const router: Router
type Bytes = Uint8Array<ArrayBuffer>
const places = [{ lat: 47.1, lon: 9.5 }, { lat: 47.2, lon: 9.6 }]
const trip = { costing: 'auto', locations: places } as const

// Every action has an entry, and there is none without an action.
same<keyof Endpoints, Action>(true)

export async function answers(): Promise<void> {
  const route = await router.route({ costing: 'truck', locations: places, costing_options: { truck: { weight: 21.8, hazmat: true } } })
  same<typeof route, RouteResponse>(true)
  const osrm = await router.route({ costing: 'auto', locations: places, format: 'osrm' })
  same<typeof osrm, OsrmResponse>(true)
  const gpx = await router.route({ costing: 'auto', locations: places, format: 'gpx' })
  same<typeof gpx, string>(true)
  const message = await router.route({ costing: 'auto', locations: places, format: 'pbf' })
  same<typeof message, Bytes>(true)
  const best = await router.optimizedRoute({ costing: 'bicycle', locations: places })
  same<typeof best, RouteResponse>(true)
  const matrix = await router.matrix({ costing: 'auto', sources: places, targets: places })
  same<typeof matrix, MatrixResponse>(true)
  const rows = await router.matrix({ costing: 'auto', sources: places, targets: places, verbose: false })
  same<typeof rows, CompactMatrixResponse>(true)
  const area = await router.isochrone({ costing: 'pedestrian', locations: places, contours: [{ time: 10, color: 'ff0000' }] })
  same<typeof area, IsochroneResponse>(true)
  const located = await router.locate({ locations: places, verbose: true })
  same<typeof located, LocateResponse>(true)
  const height = await router.height({ shape: places, range: true })
  same<typeof height, HeightResponse>(true)
  const traced = await router.traceRoute({ costing: 'auto', encoded_polyline: '' })
  same<typeof traced, RouteResponse>(true)
  const attributes = await router.traceAttributes({ costing: 'auto', shape: places, filters: { action: 'include', attributes: ['edge.names'] } })
  same<typeof attributes, TraceAttributesResponse>(true)
  const transit = await router.transitAvailable({ locations: places })
  same<typeof transit, TransitAvailableResponse>(true)
  const expansion = await router.expansion({ action: 'route', costing: 'auto', locations: places })
  same<typeof expansion, ExpansionResponse>(true)
  const centre = await router.centroid({ costing: 'pedestrian', locations: places })
  same<typeof centre, RouteResponse>(true)
  const status = await router.status({ verbose: true })
  same<typeof status, StatusResponse>(true)
  const tile = await router.tile({ tile: { x: 0, y: 0, z: 14 } })
  same<typeof tile, Bytes>(true)
}

const blocking = router.callSync('sources_to_targets', { costing: 'auto', sources: places, targets: places, verbose: false })
same<typeof blocking, CompactMatrixResponse>(true)
same<AnswerOf<'route', typeof trip>, RouteResponse>(true)

// @ts-expect-error A route needs places.
void router.route({ costing: 'auto' })
// @ts-expect-error There is no such costing.
void router.route({ costing: 'car', locations: places })
// @ts-expect-error A matrix has sources and targets.
void router.matrix({ costing: 'auto', locations: places })
// @ts-expect-error An isochrone needs contours.
void router.isochrone({ costing: 'auto', locations: places })
// @ts-expect-error A height request has a line.
void router.height({ range: true })
// @ts-expect-error A trace has points or a polyline.
void router.traceRoute({ costing: 'auto' })
// @ts-expect-error A tile has three numbers.
void router.tile({ tile: { x: 0, y: 0 } })
// @ts-expect-error An expansion names its action.
void router.expansion({ costing: 'auto', locations: places })
