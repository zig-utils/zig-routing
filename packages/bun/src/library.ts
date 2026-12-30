import type { Pointer } from 'bun:ffi'
import { existsSync } from 'node:fs'
import { join } from 'node:path'
import { CString, dlopen, FFIType, suffix, toArrayBuffer } from 'bun:ffi'

/** The `ZR_ABI_VERSION` that this package is written for. */
const abiVersion = 1

export const actions = [
  'route',
  'locate',
  'height',
  'sources_to_targets',
  'optimized_route',
  'isochrone',
  'trace_route',
  'trace_attributes',
  'transit_available',
  'expansion',
  'centroid',
  'status',
  'tile',
] as const

export type Action = (typeof actions)[number]

/** An answer as the library gives it. */
export interface RawResponse {
  /** The status that the server would answer with. */
  status: number
  contentType: string
  body: string | Uint8Array<ArrayBuffer>
}

const results = ['ok', 'cancelled', 'out_of_memory', 'invalid_argument'] as const
export type Result = (typeof results)[number]

const call = { args: [FFIType.ptr, FFIType.ptr, FFIType.u64, FFIType.i32, FFIType.ptr], returns: FFIType.i32 } as const
const pointer = { args: [FFIType.ptr], returns: FFIType.ptr } as const
const nothing = { args: [FFIType.ptr], returns: FFIType.void } as const

const symbols = {
  zr_abi_version: { args: [], returns: FFIType.u32 },
  zr_version: { args: [], returns: FFIType.cstring },
  zr_last_error: { args: [], returns: FFIType.cstring },
  zr_engine_create: { args: [FFIType.ptr, FFIType.u64, FFIType.u32], returns: FFIType.ptr },
  zr_engine_free: nothing,
  zr_actor_create: pointer,
  zr_actor_free: nothing,
  zr_actor_cancel: nothing,
  zr_actor_resume: nothing,
  zr_response_free: nothing,
  zr_route: call,
  zr_locate: call,
  zr_height: call,
  zr_sources_to_targets: call,
  zr_optimized_route: call,
  zr_isochrone: call,
  zr_trace_route: call,
  zr_trace_attributes: call,
  zr_transit_available: call,
  zr_expansion: call,
  zr_centroid: call,
  zr_status: call,
  zr_tile: call,
} as const

export type Library = ReturnType<typeof dlopen<typeof symbols>>['symbols']

/** The library for this machine: a given one, or the one in the package. */
export function libraryPath(given?: string): string {
  const path = given ?? process.env.ZIG_ROUTING_LIBRARY
    ?? join(import.meta.dir, '..', 'prebuilds', `${process.platform}-${process.arch}`, `libzig_routing.${suffix}`)
  if (!existsSync(path))
    throw new Error(`There is no zig-routing library at ${path}`)
  return path
}

export function load(path: string): Library {
  const library = dlopen(path, symbols).symbols
  const found = library.zr_abi_version()
  if (found !== abiVersion)
    throw new Error(`${path} has interface version ${found}, and this package needs ${abiVersion}`)
  return library
}

export function lastError(library: Library): string {
  return library.zr_last_error()?.toString() ?? ''
}

const encoder = new TextEncoder()

/** One actor of an engine. It blocks its thread while it answers. */
export class Actor {
  readonly pointer: Pointer
  /** A `zr_response`: data, length, status and content type. */
  private readonly response = new BigUint64Array(4)

  constructor(private readonly library: Library, engine: Pointer) {
    const created = library.zr_actor_create(engine)
    if (!created)
      throw new Error(lastError(library))
    this.pointer = Number(created) as Pointer
  }

  /** Protobuf is read if the body is bytes. */
  ask(action: Action, body: string | Uint8Array): { result: Result, response?: RawResponse } {
    const bytes = typeof body === 'string' ? encoder.encode(body) : body
    // There is no pointer to an empty array.
    const code = this.library[`zr_${action}`](this.pointer, bytes.length === 0 ? null : bytes, bytes.length, typeof body === 'string' ? 0 : 1, this.response)
    const result = results[code] ?? 'invalid_argument'
    if (result !== 'ok')
      return { result }
    try {
      const [data, length, status, type] = this.response as unknown as [bigint, bigint, bigint, bigint]
      const contentType = new CString(Number(type) as Pointer).toString()
      return { result, response: { status: Number(status & 0xFFFFFFFFn), contentType, body: this.read(Number(data) as Pointer, Number(length), contentType) } }
    }
    finally {
      this.library.zr_response_free(this.response)
    }
  }

  private read(data: Pointer, length: number, contentType: string): string | Uint8Array<ArrayBuffer> {
    const text = contentType.includes('json') || contentType.includes('xml')
    if (length === 0)
      return text ? '' : new Uint8Array()
    // Both copy, since the library takes its memory back.
    return text ? new CString(data, 0, length).toString() : new Uint8Array(toArrayBuffer(data, 0, length)).slice()
  }

  free(): void {
    this.library.zr_actor_free(this.pointer)
  }
}
