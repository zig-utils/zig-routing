import type { Pointer } from 'bun:ffi'
import type { Action, RawResponse, Result } from './library.ts'
import { Actor, lastError, load } from './library.ts'

export type ToWorker =
  | { type: 'open', library: string, engine: number }
  | { type: 'ask', action: Action, body: string | Uint8Array }
  | { type: 'close' }

export type FromWorker =
  | { type: 'opened', actor: number }
  | { type: 'answered', result: Result, response?: RawResponse, error?: string }
  | { type: 'closed' }

declare const self: Worker

let actor: Actor | undefined
let library: ReturnType<typeof load>
let failure = 'The actor is closed'

function send(message: FromWorker): void {
  self.postMessage(message)
}

self.onmessage = ({ data }: MessageEvent<ToWorker>) => {
  if (data.type === 'open') {
    try {
      library = load(data.library)
      actor = new Actor(library, data.engine as Pointer)
      send({ type: 'opened', actor: actor.pointer })
    }
    catch (error) {
      failure = String(error)
    }
  }
  else if (data.type === 'ask') {
    if (!actor)
      return send({ type: 'answered', result: 'invalid_argument', error: failure })
    const { result, response } = actor.ask(data.action, data.body)
    send({ type: 'answered', result, response, error: result === 'ok' ? undefined : lastError(library) })
  }
  else {
    actor?.free()
    actor = undefined
    send({ type: 'closed' })
  }
}
