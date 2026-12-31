import type { Action } from './library.ts'

// Requests

export type Costing = 'auto' | 'bicycle' | 'bus' | 'taxi' | 'motor_scooter' | 'motorcycle' | 'multimodal' | 'pedestrian' | 'transit' | 'truck' | 'bikeshare'

export type RoadClass = 'motorway' | 'trunk' | 'primary' | 'secondary' | 'tertiary' | 'unclassified' | 'residential' | 'service_other'

export interface Point {
  lat: number
  lon: number
}

export interface SearchFilter {
  min_road_class?: RoadClass
  max_road_class?: RoadClass
  exclude_tunnel?: boolean
  exclude_bridge?: boolean
  exclude_toll?: boolean
  exclude_ramp?: boolean
  exclude_ferry?: boolean
  exclude_closures?: boolean
  exclude_restricted?: boolean
  exclude_steps?: boolean
  level?: number
}

/** A place, and how to find the street that it is on. */
export interface Location extends Point {
  type?: 'break' | 'through' | 'via' | 'break_through'
  name?: string
  street?: string
  /** Such as `2026-05-01T08:30`, in the time of the place. */
  date_time?: string
  /** Degrees from north. */
  heading?: number
  heading_tolerance?: number
  preferred_layer?: number
  node_snap_tolerance?: number
  minimum_reachability?: number
  /** Metres. */
  radius?: number
  rank_candidates?: boolean
  preferred_side?: 'either' | 'same' | 'opposite'
  display_lat?: number
  display_lon?: number
  search_cutoff?: number
  street_side_tolerance?: number
  street_side_max_distance?: number
  street_side_cutoff?: RoadClass
  search_filter?: SearchFilter
  /** Seconds that the trip stays there. */
  waiting?: number
}

/** A point of a recorded track. */
export interface TracePoint extends Point {
  type?: 'break' | 'via'
  /** Seconds. */
  time?: number
  accuracy?: number
  radius?: number
  heading?: number
  heading_tolerance?: number
}

export interface BaseCostingOptions {
  shortest?: boolean
  maneuver_penalty?: number
  gate_cost?: number
  gate_penalty?: number
  private_access_penalty?: number
  destination_only_penalty?: number
  country_crossing_cost?: number
  country_crossing_penalty?: number
  service_penalty?: number
  service_factor?: number
  ferry_cost?: number
  use_ferry?: number
  use_tracks?: number
  use_living_streets?: number
  use_lit?: number
  exclude_unpaved?: boolean
  exclude_bridges?: boolean
  exclude_tunnels?: boolean
  exclude_ferries?: boolean
  ignore_access?: boolean
  ignore_construction?: boolean
}

export interface MotorCostingOptions extends BaseCostingOptions {
  use_highways?: number
  use_tolls?: number
  use_distance?: number
  toll_booth_cost?: number
  toll_booth_penalty?: number
  rail_ferry_cost?: number
  use_rail_ferry?: number
  alley_penalty?: number
  /** Kilometres an hour. */
  top_speed?: number
  fixed_speed?: number
  closure_factor?: number
  speed_penalty_factor?: number
  exclude_tolls?: boolean
  exclude_highways?: boolean
  exclude_cash_only_tolls?: boolean
  ignore_closures?: boolean
  ignore_restrictions?: boolean
  ignore_oneways?: boolean
  ignore_non_vehicular_restrictions?: boolean
  speed_types?: ('freeflow' | 'constrained' | 'predicted' | 'current')[]
}

/** The size of a vehicle, in metres and tonnes. */
export interface VehicleSize {
  height?: number
  width?: number
  length?: number
  weight?: number
}

export interface AutoCostingOptions extends MotorCostingOptions, VehicleSize {
  alley_factor?: number
  include_hot?: boolean
  include_hov2?: boolean
  include_hov3?: boolean
}

export interface TruckCostingOptions extends MotorCostingOptions, VehicleSize {
  axle_load?: number
  axle_count?: number
  hazmat?: boolean
  low_class_penalty?: number
  hgv_no_access_penalty?: number
  use_truck_route?: number
}

export interface MotorcycleCostingOptions extends MotorCostingOptions {
  use_trails?: number
  use_hills?: number
  use_primary?: number
}

export interface BicycleCostingOptions extends BaseCostingOptions {
  bicycle_type?: 'Road' | 'Hybrid' | 'City' | 'Cross' | 'Mountain'
  cycling_speed?: number
  use_roads?: number
  use_hills?: number
  avoid_bad_surfaces?: number
  ignore_oneways?: boolean
}

export interface PedestrianCostingOptions extends BaseCostingOptions {
  type?: 'foot' | 'wheelchair' | 'blind'
  walking_speed?: number
  walkway_factor?: number
  sidewalk_factor?: number
  alley_factor?: number
  driveway_factor?: number
  step_penalty?: number
  elevator_penalty?: number
  use_hills?: number
  max_grade?: number
  max_distance?: number
  max_hiking_difficulty?: number
}

export interface CostingOptions {
  auto?: AutoCostingOptions
  bus?: AutoCostingOptions
  taxi?: AutoCostingOptions
  truck?: TruckCostingOptions
  motorcycle?: MotorcycleCostingOptions
  motor_scooter?: MotorcycleCostingOptions
  bicycle?: BicycleCostingOptions
  pedestrian?: PedestrianCostingOptions
  [costing: string]: object | undefined
}

export type Units = 'kilometers' | 'km' | 'miles' | 'mi'

export type ShapeFormat = 'polyline6' | 'polyline5' | 'geojson' | 'no_shape'

interface CommonRequest {
  /** Comes back in the answer. */
  id?: string
  units?: Units
}

interface CostedRequest extends CommonRequest {
  costing: Costing
  costing_options?: CostingOptions
  date_time?: { type: 0 | 1 | 2 | 3, value?: string }
  exclude_locations?: Location[]
  exclude_polygons?: [lon: number, lat: number][][]
}

interface DirectionsRequest {
  /** Such as `en-US`. */
  language?: string
  directions_type?: 'none' | 'maneuvers' | 'instructions'
  shape_format?: ShapeFormat
  /** Metres between two heights along the route, or 0 for none. */
  elevation_interval?: number
  roundabout_exits?: boolean
  banner_instructions?: boolean
  voice_instructions?: boolean
  turn_lanes?: boolean
  admin_crossings?: boolean
  linear_references?: boolean
  recostings?: ({ costing: Costing, name: string } & Record<string, unknown>)[]
}

export type RouteFormat = 'json' | 'osrm' | 'gpx' | 'pbf'

export interface RouteRequest extends CostedRequest, DirectionsRequest {
  locations: Location[]
  alternates?: number
  format?: RouteFormat
}

export interface OptimizedRouteRequest extends CostedRequest, DirectionsRequest {
  locations: Location[]
  format?: RouteFormat
}

export interface MatrixRequest extends CostedRequest {
  sources: Location[]
  targets: Location[]
  /** False for rows of numbers instead of an object for each pair. */
  verbose?: boolean
  matrix_locations?: number
  shape_format?: ShapeFormat
  format?: 'json' | 'osrm' | 'pbf'
}

export interface IsochroneRequest extends CostedRequest {
  locations: Location[]
  /** Minutes or kilometres, and six hexadecimal digits for the colour. */
  contours: { time?: number, distance?: number, color?: string }[]
  polygons?: boolean
  denoise?: number
  /** Metres. */
  generalize?: number
  show_locations?: boolean
  reverse?: boolean
  format?: 'json' | 'pbf'
}

export interface LocateRequest extends CommonRequest {
  locations: Location[]
  costing?: Costing
  costing_options?: CostingOptions
  verbose?: boolean
}

interface HeightOptions extends CommonRequest {
  /** Add the metres from the start to each height. */
  range?: boolean
  /** Digits after the point. */
  height_precision?: number
  resample_distance?: number
  shape_format?: ShapeFormat
}

export type HeightRequest = HeightOptions & ({ shape: Point[] } | { encoded_polyline: string })

type Track = { shape: TracePoint[] } | { encoded_polyline: string }

interface TraceOptions extends CostedRequest {
  shape_match?: 'edge_walk' | 'map_snap' | 'walk_or_snap'
  trace_options?: { search_radius?: number, gps_accuracy?: number, breakage_distance?: number, interpolation_distance?: number, turn_penalty_factor?: number }
  /** The time of the first point, in seconds since 1970. */
  begin_time?: number
  durations?: number[]
  use_timestamps?: boolean
}

export type TraceRouteRequest = TraceOptions & DirectionsRequest & Track & { alternates?: number, format?: RouteFormat }

export type TraceAttributesRequest = TraceOptions & Track & {
  filters?: { attributes: string[], action: 'include' | 'exclude' }
  shape_format?: ShapeFormat
  format?: 'json' | 'pbf'
}

export interface TransitAvailableRequest extends CommonRequest {
  locations: Location[]
}

export type ExpansionRequest = (
  | ({ action: 'route' } & RouteRequest)
  | ({ action: 'isochrone' } & IsochroneRequest)
  | ({ action: 'sources_to_targets' } & MatrixRequest)
) & {
  expansion_properties?: ('duration' | 'distance' | 'cost' | 'edge_id' | 'pred_edge_id' | 'edge_status' | 'travel_mode' | 'expansion_type')[]
  skip_opposites?: boolean
  dedupe?: boolean
}

export interface CentroidRequest extends CostedRequest, DirectionsRequest {
  locations: Location[]
  format?: 'json' | 'pbf'
}

export interface StatusRequest {
  verbose?: boolean
}

export interface TileRequest {
  tile: { x: number, y: number, z: number }
}

// Answers

export interface Warning {
  code: number
  text: string
}

export interface LineString {
  type: 'LineString'
  coordinates: [lon: number, lat: number][]
}

/** An encoded polyline, or a line if `shape_format` is `geojson`. */
export type Shape = string | LineString

export interface TripLocation extends Point {
  type: 'break' | 'through' | 'via' | 'break_through'
  original_index: number
  name?: string
  street?: string
  heading?: number
  waiting?: number
  side_of_street?: 'left' | 'right'
  date_time?: string
  time_zone_offset?: string
  time_zone_name?: string
}

export interface TripSummary {
  /** Seconds. */
  time: number
  /** Kilometres or miles, as asked for. */
  length: number
  cost: number
  has_time_restrictions: boolean
  has_toll: boolean
  has_highway: boolean
  has_ferry: boolean
  min_lat: number
  min_lon: number
  max_lat: number
  max_lon: number
  level_changes?: [shapeIndex: number, level: number][]
}

export interface SignElement {
  text: string
  consecutive_count?: number
  is_route_number?: boolean
}

export interface Maneuver {
  type: number
  instruction?: string
  verbal_transition_alert_instruction?: string
  verbal_succinct_transition_instruction?: string
  verbal_pre_transition_instruction?: string
  verbal_post_transition_instruction?: string
  street_names?: string[]
  begin_street_names?: string[]
  time: number
  length: number
  cost: number
  begin_shape_index: number
  end_shape_index: number
  bearing_before?: number
  bearing_after?: number
  toll?: boolean
  highway?: boolean
  ferry?: boolean
  rough?: boolean
  gate?: boolean
  has_time_restrictions?: boolean
  roundabout_exit_count?: number
  depart_instruction?: string
  verbal_depart_instruction?: string
  arrive_instruction?: string
  verbal_arrive_instruction?: string
  verbal_multi_cue?: boolean
  travel_mode: 'drive' | 'pedestrian' | 'bicycle' | 'transit'
  travel_type: string
  sign?: {
    exit_number_elements?: SignElement[]
    exit_branch_elements?: SignElement[]
    exit_toward_elements?: SignElement[]
    exit_name_elements?: SignElement[]
  }
  lanes?: { directions: number, valid?: number, active?: number }[]
  transit_info?: Record<string, unknown>
}

export interface Leg {
  summary: TripSummary
  maneuvers?: Maneuver[]
  shape?: Shape
  elevation_interval?: number
  elevation?: number[]
}

export interface Trip {
  locations: TripLocation[]
  legs: Leg[]
  summary: TripSummary
  status_message: string
  status: number
  units: 'kilometers' | 'miles'
  language: string
  admins?: { country_code: string, country_text: string, state_code: string, state_text: string }[]
  linear_references?: string[]
}

export interface RouteResponse {
  trip: Trip
  alternates?: { trip: Trip }[]
  warnings?: Warning[]
  id?: string
}

export interface MatrixCell {
  from_index: number
  to_index: number
  /** Seconds, or null if no street connects the two. */
  time: number | null
  distance: number | null
  cost: number | null
  date_time?: string
  time_zone_offset?: string
  time_zone_name?: string
  begin_heading?: number
  end_heading?: number
  begin_lat?: number
  begin_lon?: number
  end_lat?: number
  end_lon?: number
  shape?: Shape
}

interface MatrixAnswer {
  units: 'kilometers' | 'miles'
  algorithm: string
  warnings?: Warning[]
  id?: string
}

export interface MatrixResponse extends MatrixAnswer {
  sources_to_targets: MatrixCell[][]
  sources: Point[]
  targets: Point[]
}

/** The answer to a request with `verbose: false`. */
export interface CompactMatrixResponse extends MatrixAnswer {
  sources_to_targets: {
    durations: (number | null)[][]
    distances: (number | null)[][]
    shapes?: (Shape | null)[][]
  }
}

export interface Feature<Geometry, Properties> {
  type: 'Feature'
  geometry: Geometry
  properties: Properties
}

export interface FeatureCollection<Geometry, Properties> {
  type: 'FeatureCollection'
  features: Feature<Geometry, Properties>[]
}

export type IsochroneGeometry =
  | LineString
  | { type: 'Polygon', coordinates: [number, number][][] }
  | { type: 'MultiPolygon', coordinates: [number, number][][][] }
  | { type: 'Point', coordinates: [number, number] }
  | { type: 'MultiPoint', coordinates: [number, number][] }

export interface IsochroneProperties {
  contour?: number
  metric?: 'time' | 'distance'
  color?: string
  opacity?: number
  fill?: string
  fillColor?: string
  fillOpacity?: number
  type?: 'input' | 'snapped'
  location_index?: number
}

export interface IsochroneResponse extends FeatureCollection<IsochroneGeometry, IsochroneProperties> {
  warnings?: Warning[]
  id?: string
}

export interface LocatedEdge {
  way_id: number
  correlated_lat: number
  correlated_lon: number
  side_of_street: 'left' | 'right' | 'neither'
  percent_along: number
  /** With `verbose`. */
  distance?: number
  heading?: number
  linear_reference?: string
  outbound_reach?: number
  inbound_reach?: number
  edge_id?: Record<string, unknown>
  edge_info?: Record<string, unknown>
  edge?: Record<string, unknown>
  [detail: string]: unknown
}

export interface LocatedPlace {
  input_lat: number
  input_lon: number
  edges: LocatedEdge[] | null
  nodes: (Point & Record<string, unknown>)[] | null
  warnings?: Warning[]
}

export type LocateResponse = LocatedPlace[]

export interface HeightResponse {
  /** Metres, or null where there is no data. */
  height?: (number | null)[]
  /** With `range`: the metres from the start and the height there. */
  range_height?: [metres: number, height: number | null][]
  shape?: Point[] | LineString
  encoded_polyline?: string
  warnings?: Warning[]
  id?: string
}

export interface TraceEdge {
  names?: string[]
  length?: number
  speed?: number
  road_class?: string
  begin_shape_index?: number
  end_shape_index?: number
  way_id?: number
  id?: number
  surface?: string
  use?: string
  end_node?: Record<string, unknown>
  [attribute: string]: unknown
}

export interface MatchedPoint extends Point {
  type: 'matched' | 'interpolated' | 'unmatched'
  edge_index?: number
  distance_along_edge?: number
  distance_from_trace_point?: number
  begin_route_discontinuity?: boolean
  end_route_discontinuity?: boolean
}

export interface TraceAttributesResponse {
  units: 'kilometers' | 'miles'
  shape?: Shape
  edges?: TraceEdge[]
  matched_points?: MatchedPoint[]
  admins?: Record<string, string>[]
  osm_changeset?: number
  confidence_score?: number
  raw_score?: number
  shape_attributes?: Record<string, number[]>
  alternate_paths?: Omit<TraceAttributesResponse, 'alternate_paths'>[]
  warnings?: Warning[]
  id?: string
}

export type TransitAvailableResponse = (Point & { istransit: boolean, radius: number })[]

export type ExpansionResponse = {
  type: 'FeatureCollection'
  features: (Feature<LineString, Record<string, unknown>> | Feature<{ type: 'MultiLineString', coordinates: [number, number][][] }, Record<string, unknown[]>>)[]
  properties?: Record<string, unknown>
}

export interface StatusResponse {
  version: string
  tileset_last_modified: number
  available_actions: Action[]
  warnings?: Warning[]
  /** With `verbose`, where the configuration allows it. */
  has_tiles?: boolean
  has_admins?: boolean
  has_timezones?: boolean
  has_live_traffic?: boolean
  bbox?: FeatureCollection<IsochroneGeometry, Record<string, unknown>>
  [detail: string]: unknown
}

export interface OsrmResponse {
  code: 'Ok'
  routes?: ({ distance: number, duration: number, weight: number, weight_name: string, legs: Record<string, unknown>[], geometry?: Shape } & Record<string, unknown>)[]
  matchings?: Record<string, unknown>[]
  tracepoints?: (Record<string, unknown> | null)[]
  waypoints?: { name: string, location: [lon: number, lat: number], distance: number, [detail: string]: unknown }[]
  durations?: (number | null)[][]
  distances?: (number | null)[][]
  sources?: Record<string, unknown>[]
  destinations?: Record<string, unknown>[]
  [detail: string]: unknown
}

/** What each action takes and gives. */
export interface Endpoints {
  route: { request: RouteRequest, response: RouteResponse }
  locate: { request: LocateRequest, response: LocateResponse }
  height: { request: HeightRequest, response: HeightResponse }
  sources_to_targets: { request: MatrixRequest, response: MatrixResponse }
  optimized_route: { request: OptimizedRouteRequest, response: RouteResponse }
  isochrone: { request: IsochroneRequest, response: IsochroneResponse }
  trace_route: { request: TraceRouteRequest, response: RouteResponse }
  trace_attributes: { request: TraceAttributesRequest, response: TraceAttributesResponse }
  transit_available: { request: TransitAvailableRequest, response: TransitAvailableResponse }
  expansion: { request: ExpansionRequest, response: ExpansionResponse }
  centroid: { request: CentroidRequest, response: RouteResponse }
  status: { request: StatusRequest, response: StatusResponse }
  /** A Mapbox vector tile. */
  tile: { request: TileRequest, response: Uint8Array<ArrayBuffer> }
}

/** The answer to a request, which its `format` and `verbose` decide too. */
export type AnswerOf<A extends Action, R> =
  R extends { format: 'pbf' } ? Uint8Array<ArrayBuffer>
    : R extends { format: 'gpx' } ? string
      : R extends { format: 'osrm' } ? OsrmResponse
        : A extends 'sources_to_targets' ? R extends { verbose: false } ? CompactMatrixResponse : MatrixResponse
          : Endpoints[A]['response']
