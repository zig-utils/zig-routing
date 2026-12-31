import type { Pointer } from 'bun:ffi'
import type { Action, Library, RawResponse } from './library.ts'
import type { AnswerOf, Endpoints } from './types.ts'
import type { FromWorker, ToWorker } from './worker.ts'
import { readFileSync } from 'node:fs'
import { availableParallelism } from 'node:os'
import { Actor, lastError, libraryPath, load } from './library.ts'

export interface RouterOptions {
  /** The path of a valhalla.json, or what is in it. */
  config: string | Record<string, unknown>
  /**
   * How many requests are answered at once besides the blocking ones. Each has
   * a thread, which starts when it is first needed. One less than there are
   * processors unless it is given.
   */
  workers?: number
  /** The path of the shared library, instead of the one in this package. */
  library?: string
}

export interface CallOptions {
  /** Give up the request. The promise rejects with the reason at once. */
  signal?: AbortSignal
}

/** The body of a request that the router refused. */
export interface ErrorBody {
  error_code?: number
  error?: string
  status_code?: number
  status?: string
  /** In the OSRM format. */
  code?: string
  message?: string
}

/** The router answered with a status other than 200. */
export class RouterError extends Error {
  override readonly name = 'RouterError'

  constructor(readonly action: Action, readonly status: number, readonly body: ErrorBody) {
    super(body.error ?? body.message ?? `/${action} answered with status ${status}`)
  }

  /** Valhalla's number for the error, such as 442 if there is no path. */
  get code(): number | undefined {
    return this.body.error_code
  }
}

interface Job {
  action: Action
  body: string | Uint8Array
  resolve: (response: RawResponse) => void
  reject: (reason: unknown) => void
  thread?: Thread
}

/** A worker with an actor of its own, which answers one job at a time. */
class Thread {
  job?: Job
  private actor?: Pointer
  private cancelled = false
  private closed?: () => void
  private readonly worker = new Worker(new URL('./worker.ts', import.meta.url))

  constructor(private readonly library: Library, path: string, engine: Pointer, private readonly idle: (thread: Thread) => void) {
    this.worker.onmessage = ({ data }: MessageEvent<FromWorker>) => this.receive(data)
    this.worker.onerror = event => this.settle(undefined, new Error(event.message))
    this.send({ type: 'open', library: path, engine })
  }

  start(job: Job): void {
    this.job = job
    job.thread = this
    // Only a worker with a job keeps the process alive.
    this.worker.ref()
    this.send({ type: 'ask', action: job.action, body: job.body })
  }

  /** The job stays until the worker answers, so nothing else is cancelled. */
  cancel(): void {
    this.cancelled = true
    if (this.actor)
      this.library.zr_actor_cancel(this.actor)
  }

  async close(): Promise<void> {
    const closed = new Promise<void>(resolve => this.closed = resolve)
    this.worker.ref()
    this.cancel()
    this.send({ type: 'close' })
    await closed
    this.worker.terminate()
  }

  private send(message: ToWorker): void {
    this.worker.postMessage(message)
  }

  private receive(message: FromWorker): void {
    if (message.type === 'opened') {
      this.actor = message.actor as Pointer
      if (this.cancelled)
        this.library.zr_actor_cancel(this.actor)
    }
    else if (message.type === 'closed') {
      this.closed?.()
    }
    else if (message.response) {
      this.settle(message.response)
    }
    else {
      this.settle(undefined, new Error(message.error || message.result))
    }
  }

  private settle(response?: RawResponse, error?: Error): void {
    const job = this.job
    this.job = undefined
    if (this.closed)
      return
    if (this.cancelled && this.actor)
      this.library.zr_actor_resume(this.actor)
    this.cancelled = false
    this.worker.unref()
    if (response)
      job?.resolve(response)
    else
      job?.reject(error)
    this.idle(this)
  }
}

/** A graph that is open in this process. */
export class Router {
  private readonly library: Library
  private readonly path: string
  private engine?: Pointer
  private blocking?: Actor
  private readonly most: number
  private readonly threads: Thread[] = []
  private readonly free: Thread[] = []
  private readonly waiting = new Set<Job>()

  constructor(options: RouterOptions) {
    this.path = libraryPath(options.library)
    this.library = load(this.path)
    this.most = options.workers ?? Math.max(1, availableParallelism() - 1)
    if (!Number.isInteger(this.most) || this.most < 0)
      throw new RangeError('workers has to be a whole number')
    const config = typeof options.config === 'string' ? readFileSync(options.config) : Buffer.from(JSON.stringify(options.config))
    const engine = this.library.zr_engine_create(config, config.length, this.most + 1)
    if (!engine)
      throw new Error(lastError(this.library))
    this.engine = Number(engine) as Pointer
  }

  /** The version of the library. */
  get version(): string {
    return this.library.zr_version()?.toString() ?? ''
  }

  /** Ask on another thread. */
  async call<A extends Action, const R extends Endpoints[A]['request']>(action: A, request: R, options: CallOptions = {}): Promise<AnswerOf<A, R>> {
    return answer<A, R>(action, await this.send(action, JSON.stringify(request), options))
  }

  /** Ask on this thread, which waits for the answer. */
  callSync<A extends Action, const R extends Endpoints[A]['request']>(action: A, request: R): AnswerOf<A, R> {
    return answer<A, R>(action, this.sendSync(action, JSON.stringify(request)))
  }

  /** The answer as it comes, whatever its status. Bytes are a `valhalla.Api` message. */
  send(action: Action, body: string | Uint8Array, { signal }: CallOptions = {}): Promise<RawResponse> {
    return new Promise((resolve, reject) => {
      this.opened()
      signal?.throwIfAborted()
      if (this.most === 0)
        throw new Error('The router was opened without workers')
      const abort = (): void => {
        reject(signal!.reason)
        if (job.thread)
          job.thread.cancel()
        else
          this.waiting.delete(job)
      }
      const done = (): void => signal?.removeEventListener('abort', abort)
      const job: Job = {
        action,
        body,
        resolve: (response) => {
          done()
          resolve(response)
        },
        reject: (reason) => {
          done()
          reject(reason)
        },
      }
      signal?.addEventListener('abort', abort, { once: true })
      this.waiting.add(job)
      if (this.free.length === 0 && this.threads.length < this.most) {
        const thread = new Thread(this.library, this.path, this.engine!, idle => this.next(idle))
        this.threads.push(thread)
        this.next(thread)
      }
      else {
        const thread = this.free.pop()
        if (thread)
          this.next(thread)
      }
    })
  }

  /** The same on this thread. */
  sendSync(action: Action, body: string | Uint8Array): RawResponse {
    const engine = this.opened()
    this.blocking ??= new Actor(this.library, engine)
    const { result, response } = this.blocking.ask(action, body)
    if (!response)
      throw new Error(lastError(this.library) || result)
    return response
  }

  route<const R extends Endpoints['route']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'route', R>> {
    return this.call('route', request, options)
  }

  locate<const R extends Endpoints['locate']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'locate', R>> {
    return this.call('locate', request, options)
  }

  height<const R extends Endpoints['height']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'height', R>> {
    return this.call('height', request, options)
  }

  matrix<const R extends Endpoints['sources_to_targets']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'sources_to_targets', R>> {
    return this.call('sources_to_targets', request, options)
  }

  optimizedRoute<const R extends Endpoints['optimized_route']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'optimized_route', R>> {
    return this.call('optimized_route', request, options)
  }

  isochrone<const R extends Endpoints['isochrone']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'isochrone', R>> {
    return this.call('isochrone', request, options)
  }

  traceRoute<const R extends Endpoints['trace_route']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'trace_route', R>> {
    return this.call('trace_route', request, options)
  }

  traceAttributes<const R extends Endpoints['trace_attributes']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'trace_attributes', R>> {
    return this.call('trace_attributes', request, options)
  }

  transitAvailable<const R extends Endpoints['transit_available']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'transit_available', R>> {
    return this.call('transit_available', request, options)
  }

  expansion<const R extends Endpoints['expansion']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'expansion', R>> {
    return this.call('expansion', request, options)
  }

  centroid<const R extends Endpoints['centroid']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'centroid', R>> {
    return this.call('centroid', request, options)
  }

  status<const R extends Endpoints['status']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'status', R>> {
    return this.call('status', request, options)
  }

  tile<const R extends Endpoints['tile']['request']>(request: R, options?: CallOptions): Promise<AnswerOf<'tile', R>> {
    return this.call('tile', request, options)
  }

  /** Give up all requests and close the graph. */
  async close(): Promise<void> {
    const engine = this.engine
    if (!engine)
      return
    this.engine = undefined
    const closed = new Error('The router is closed')
    for (const job of this.waiting) job.reject(closed)
    this.waiting.clear()
    this.blocking?.free()
    for (const thread of this.threads) thread.job?.reject(closed)
    await Promise.all(this.threads.map(thread => thread.close()))
    this.library.zr_engine_free(engine)
  }

  async [Symbol.asyncDispose](): Promise<void> {
    await this.close()
  }

  private opened(): Pointer {
    if (!this.engine)
      throw new Error('The router is closed')
    return this.engine
  }

  private next(thread: Thread): void {
    for (const job of this.waiting) {
      this.waiting.delete(job)
      return thread.start(job)
    }
    this.free.push(thread)
  }
}

function answer<A extends Action, R>(action: A, response: RawResponse): AnswerOf<A, R> {
  const { status, contentType, body } = response
  const value = typeof body === 'string' && contentType.includes('json') && body.length !== 0 ? JSON.parse(body) : body
  if (status !== 200)
    throw new RouterError(action, status, typeof value === 'object' && !(value instanceof Uint8Array) ? value : {})
  return value
}
