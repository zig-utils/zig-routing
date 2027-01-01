#!/usr/bin/env bun
// How long the first requests take after a server starts with none of its files
// in memory, next to the same requests on a server that has run for a while.
// Needs Linux with GNU dd, to take files out of the page cache.
//
//   bun bench/cold-start.ts --zr zig-out/bin/zr --bundle DIR --centre LAT,LNG [--centre LAT,LNG ...]
//     [--costing auto] [--rounds 100] [--wait 0] [--wait 1000] [--places 64] [--places 0]
//     [--seed 1] [--out bench/experiments/cold-start.json]
//
// Requests are routes inside the towns at the centres. Before each start other
// routes in the same towns were asked for, which is what `recent_places` keeps.
import { mkdtempSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { cpus, tmpdir } from 'node:os'
import { join } from 'node:path'
import { parseArgs } from 'node:util'

const { values } = parseArgs({
  options: {
    zr: { type: 'string', default: 'zig-out/bin/zr' },
    bundle: { type: 'string' },
    centre: { type: 'string', multiple: true },
    costing: { type: 'string', default: 'auto' },
    rounds: { type: 'string', default: '100' },
    wait: { type: 'string', multiple: true, default: ['0', '1000'] },
    places: { type: 'string', multiple: true, default: ['0', '64'] },
    seed: { type: 'string', default: '1' },
    out: { type: 'string' },
  },
})
const { bundle, centre: centres } = values
if (!bundle || !centres?.length) throw new Error('--bundle and --centre are needed')
const rounds = Number(values.rounds)
/** Requests after each start. The first is the one that matters most. */
const each = 5

// xorshift32, so that a seed gives the same requests again.
let state = Number(values.seed) >>> 0 || 1
function random(): number {
  state ^= state << 13
  state ^= state >>> 17
  state ^= state << 5
  return (state >>> 0) / 2 ** 32
}

function route(): string {
  const [lat, lon] = centres![Math.floor(random() * centres!.length)]!.split(',').map(Number) as [number, number]
  const place = () => ({ lat: lat + (random() - 0.5) * 0.06, lon: lon + (random() - 0.5) * 0.09 })
  return JSON.stringify({ costing: values.costing, locations: [place(), place()] })
}

const work = mkdtempSync(join(tmpdir(), 'zr-cold-'))

function files(): string[] {
  return readdirSync(bundle!, { recursive: true, withFileTypes: true }).filter(entry => entry.isFile()).map(entry => join(entry.parentPath, entry.name))
}

function evict(): void {
  for (const file of files()) {
    const { exitCode, stderr } = Bun.spawnSync(['dd', `if=${file}`, 'iflag=nocache', 'count=0', 'status=none'])
    if (exitCode !== 0) throw new Error(`${file} stays in memory: ${stderr}`)
  }
}

type Server = { url: string, process: Bun.Subprocess, ready: number }

async function start(places: number): Promise<Server> {
  const listener = Bun.listen({ hostname: '127.0.0.1', port: 0, socket: { data() {} } })
  const { port } = listener
  listener.stop(true)
  const config = join(work, 'zr.json')
  writeFileSync(config, JSON.stringify({
    httpd: { service: { listen: `tcp://127.0.0.1:${port}` } },
    zig_routing: { bundle_path: bundle, recent_places: places, threads: 2, metric_preload: [JSON.stringify({ costing: values.costing })] },
  }))
  const began = performance.now()
  const process = Bun.spawn([values.zr, '--config', config, 'serve'], { stdout: 'ignore', stderr: 'inherit' })
  const url = `http://127.0.0.1:${port}`
  while (!(await fetch(`${url}/status`).then(r => r.ok, () => false))) {
    if (process.exitCode !== null || performance.now() - began > 60_000) throw new Error('the server did not start')
    await Bun.sleep(1)
  }
  return { url, process, ready: performance.now() - began }
}

async function stop(server: Server): Promise<void> {
  server.process.kill('SIGTERM')
  if (await server.process.exited !== 0) throw new Error('the server did not end well')
}

let refused = ''

/** Milliseconds, or nothing if there is no route. */
async function ask(server: Server, body: string): Promise<number | undefined> {
  const began = performance.now()
  const response = await fetch(`${server.url}/route`, { method: 'POST', body })
  const text = await response.text()
  const took = performance.now() - began
  if (response.status >= 500) throw new Error(`${response.status} ${body}`)
  if (!response.ok) refused = `${response.status} ${text}`
  return response.ok ? took : undefined
}

function at(times: number[], share: number): number {
  const sorted = [...times].sort((a, b) => a - b)
  return Math.round(sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * share))]! * 100) / 100
}

try {
  // The first start may build the metric.
  let server = await start(0)
  const traffic = Array.from({ length: 200 }, route)
  const wanted: string[] = []
  while (wanted.length < rounds * each) {
    const body = route()
    if (await ask(server, body) !== undefined) wanted.push(body)
  }
  // Metrics and tables are files that appear when they are done.
  for (let before = ''; ;) {
    await Bun.sleep(20_000)
    const now = files().join()
    if (now === before) break
    before = now
  }
  const warm: number[] = []
  for (let round = 0; round < 3; round++) {
    warm.length = 0
    for (const body of wanted) warm.push((await ask(server, body))!)
  }
  await stop(server)
  const firsts = (times: number[]) => times.filter((_, i) => i % each === 0)
  const rows: Record<string, number | string>[] = [{ server: 'warm', first_p50: at(firsts(warm), 0.5), first_p99: at(firsts(warm), 0.99), next_p50: at(warm, 0.5), next_p99: at(warm, 0.99) }]

  // A new process with all files in memory shows what is not about the disk.
  const starts = [{ places: 0, wait: 2000, evicted: false }, ...values.places.map(Number).flatMap(places => values.wait.map(Number).map(wait => ({ places, wait, evicted: true })))]
  for (const { places, wait, evicted } of starts) {
    const [first, next, ready]: [number[], number[], number[]] = [[], [], []]
    const errors: string[] = []
    for (let round = 0; round < rounds; round++) {
      if (round % 10 === 0) {
        server = await start(places)
        // It has to have read the list of the run before.
        await Bun.sleep(1000)
        for (const body of traffic) await ask(server, body)
        await stop(server)
      }
      if (evicted) evict()
      server = await start(places)
      ready.push(server.ready)
      await Bun.sleep(wait)
      for (let i = 0; i < each; i++) {
        const took = await ask(server, wanted[round * each + i]!)
        if (took === undefined) errors.push(refused)
        else (i ? next : first).push(took)
      }
      await stop(server)
    }
    for (const error of new Set(errors)) console.log(`REFUSED ${errors.filter(other => other === error).length} ${error}`)
    rows.push({ refused: errors.length, server: `${evicted ? 'cold' : 'files in memory'}, ${places} places, asked after ${wait} ms`, ready_p99: at(ready, 0.99), first_p50: at(first, 0.5), first_p99: at(first, 0.99), next_p50: at(next, 0.5), next_p99: at(next, 0.99) })
  }
  for (const row of rows) console.log(`COLD ${JSON.stringify(row)}`)
  if (values.out) writeFileSync(values.out, `${JSON.stringify({ cpu: cpus()[0]?.model, cpus: cpus().length, costing: values.costing, centres, rounds, seed: Number(values.seed), milliseconds: rows }, null, 2)}\n`)
}
finally {
  rmSync(work, { recursive: true })
}
