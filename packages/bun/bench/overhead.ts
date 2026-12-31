// What a call costs besides the work of the engine: compare the first two rows
// with `zig build soak-capi`, which makes the same request from C.
import { readFileSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { suffix } from 'bun:ffi'
import { Router } from '../src/index.ts'

const root = resolve(import.meta.dir, '..', '..', '..')
const fixture = join(root, 'zig-out', 'capi-fixture')
const config = JSON.parse(readFileSync(join(fixture, 'config.json'), 'utf8'))
config.zig_routing.bundle_path = join(fixture, 'bundle')
const request = JSON.parse(readFileSync(join(fixture, 'request.json'), 'utf8'))
const text = JSON.stringify(request)

async function measure(name: string, call: () => unknown): Promise<void> {
  const samples: number[] = []
  for (let i = 0; i < 60_000; i++) {
    const start = Bun.nanoseconds()
    await call()
    if (i >= 10_000)
      samples.push(Bun.nanoseconds() - start)
  }
  samples.sort((a, b) => a - b)
  const at = (share: number): string => (samples[Math.floor(samples.length * share)]! / 1000).toFixed(1)
  const mean = samples.reduce((sum, sample) => sum + sample) / samples.length / 1000
  console.log(`BUN ${name}: mean ${mean.toFixed(1)} us, p50 ${at(0.5)}, p95 ${at(0.95)}, p99 ${at(0.99)}`)
}

async function main(): Promise<void> {
  await using router = new Router({ config, library: process.env.ZIG_ROUTING_LIBRARY ?? join(root, 'zig-out', 'lib', `libzig_routing.${suffix}`), workers: 1 })
  await measure('this thread, text', () => router.sendSync('route', text))
  await measure('this thread, objects', () => router.callSync('route', request))
  await measure('another thread, text', () => router.send('route', text))
  await measure('another thread, objects', () => router.route(request))
}

void main()
